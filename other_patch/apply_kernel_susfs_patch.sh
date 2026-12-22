#!/usr/bin/env bash
set -uo pipefail

COMMON_DIR="${1:?Usage: apply_kernel_susfs_patch.sh <kernel_common_dir> <patch_file>}"
PATCH_FILE="${2:?Usage: apply_kernel_susfs_patch.sh <kernel_common_dir> <patch_file>}"
PY="${PYTHON:-python3}"
"$PY" -c '' >/dev/null 2>&1 || PY=python

fail() { echo "::error::$1"; exit 1; }
info() { echo "  $*"; }

[[ -d "$COMMON_DIR" ]] || fail "Kernel directory not found: $COMMON_DIR"
[[ -f "$PATCH_FILE" ]] || fail "SUSFS patch not found: $PATCH_FILE"
COMMON_DIR="$(cd "$COMMON_DIR" && pwd)"
PATCH_FILE="$(cd "$(dirname "$PATCH_FILE")" && pwd)/$(basename "$PATCH_FILE")"
cd "$COMMON_DIR" || fail "Cannot enter kernel directory: $COMMON_DIR"

SHIMMED=()
patch_uses_context() {
  local file="$1" line="$2"
  awk -v header="diff --git a/$file b/$file" -v ctx=" $line" '
    $0 == header { insec = 1; next }
    /^diff --git / { insec = 0 }
    insec && $0 == ctx { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$PATCH_FILE"
}

add_shim() {
  "$PY" - "$1" "$2" "$3" <<'PY'
import sys
path, line, anchor = sys.argv[1:]
with open(path, encoding="utf-8", errors="surrogateescape") as stream:
    lines = stream.readlines()
if any(item.rstrip("\n") == line for item in lines):
    sys.exit(3)
for index, item in enumerate(lines):
    if item.rstrip("\n") == anchor:
        lines.insert(index + 1, line + "\n")
        with open(path, "w", encoding="utf-8", errors="surrogateescape") as stream:
            stream.writelines(lines)
        sys.exit(0)
sys.exit(4)
PY
}

del_shim() {
  "$PY" - "$1" "$2" <<'PY'
import sys
path, line = sys.argv[1:]
with open(path, encoding="utf-8", errors="surrogateescape") as stream:
    lines = stream.readlines()
for index, item in enumerate(lines):
    if item.rstrip("\n") == line:
        del lines[index]
        with open(path, "w", encoding="utf-8", errors="surrogateescape") as stream:
            stream.writelines(lines)
        sys.exit(0)
sys.exit(3)
PY
}

shim_candidate() {
  local file="$1" line="$2" anchor="$3"
  [[ -f "$file" ]] || return 0
  patch_uses_context "$file" "$line" || return 0
  grep -qxF "$line" "$file" && return 0
  grep -qxF "$anchor" "$file" || return 0
  if add_shim "$file" "$line" "$anchor"; then
    SHIMMED+=("$file"$'\t'"$line")
    info "Added temporary patch context: $file"
  fi
}

shim_candidate fs/namespace.c '#include <trace/hooks/blk.h>' '#include "internal.h"'
shim_candidate fs/proc/task_mmu.c '#include <trace/hooks/mm.h>' '#include <linux/pkeys.h>'
shim_candidate fs/exec.c '#include <linux/dma-buf.h>' '#include <linux/ksm.h>'

patch -p1 --forward --no-backup-if-mismatch < "$PATCH_FILE" >/tmp/susfs_kernel_patch.log 2>&1
patch_rc=$?
grep -E 'FAILED|Hunk #' /tmp/susfs_kernel_patch.log || true
[[ "$patch_rc" -le 1 ]] || fail "SUSFS patch command failed (rc=$patch_rc)"

for entry in "${SHIMMED[@]}"; do
  file="${entry%%$'\t'*}"
  line="${entry##*$'\t'}"
  del_shim "$file" "$line" || fail "Could not remove temporary patch context: $file"
done

if [[ -f fs/proc/task_mmu.c.rej ]] && grep -q 'SUSFS_IS_INODE_SUS_MAP' fs/proc/task_mmu.c.rej; then
  "$PY" <<'PY'
import sys
path = "fs/proc/task_mmu.c"
with open(path, encoding="utf-8", errors="surrogateescape") as stream:
    source = stream.read()

start = source.find("static int show_smap(struct seq_file *m, void *v)")
if start < 0:
    sys.exit(2)
brace = source.find("{", start)
statement = source.find("\n\tif (", brace)
declaration = source.find("struct mem_size_stats mss", brace, statement)
if min(brace, statement, declaration) < 0:
    sys.exit(2)
block = (
    "\n#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
    "\tif (vma->vm_file && SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))\n"
    "\t\treturn 0;\n"
    "#endif\n"
)
if "SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))" not in source[start:statement]:
    source = source[:statement] + block + source[statement:]

start = source.find("static int show_smaps_rollup(struct seq_file *m, void *v)")
if start < 0:
    sys.exit(2)
end = source.find("\nstatic ", start + 10)
segment = source[start:end if end > 0 else len(source)]
gather = "\t\tsmap_gather_stats(vma, &mss, 0);\n"
if "bypass_orig_flow" not in segment:
    position = segment.find(gather)
    if position < 0:
        sys.exit(2)
    tail = "\t\tlast_vma_end = vma->vm_end;\n"
    tail_position = segment.find(tail, position)
    if tail_position < 0:
        sys.exit(2)
    segment = (
        segment[:position]
        + "#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
        + "\t\tif (vma->vm_file && SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))\n"
        + "\t\t\tgoto bypass_orig_flow;\n"
        + "#endif\n"
        + gather
        + "#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
        + "bypass_orig_flow:\n"
        + "#endif\n"
        + segment[tail_position:]
    )
    source = source[:start] + segment + (source[end:] if end > 0 else "")

with open(path, "w", encoding="utf-8", errors="surrogateescape") as stream:
    stream.write(source)
PY
  [[ "$?" -eq 0 ]] || fail "Could not adapt SUSFS sus_map hunks in task_mmu.c"
  rm -f fs/proc/task_mmu.c.rej
fi

if grep -q 'for (p = ksu_susfs_prefixes;' scripts/kallsyms.c 2>/dev/null; then
  "$PY" <<'PY'
import re
import sys
path = "scripts/kallsyms.c"
with open(path, encoding="utf-8", errors="surrogateescape") as stream:
    source = stream.read()
start = source.find("static bool is_ignored_symbol(")
match = re.search(r"\n\}[ \t]*(?:\n|\Z)", source[start:]) if start >= 0 else None
if not match:
    sys.exit(2)
end = start + match.end()
function = source[start:end]
anchor = "\tif (ksu_susfs_symbol_hide)\n\t\tfor (p = ksu_susfs_prefixes;"
position = function.find(anchor)
if position < 0:
    sys.exit(2)
if not re.search(r"\bconst\s+char\s*\*\s*(?:const\s*)?\*\s*p\b", function[:position]):
    function = function[:position] + "\tconst char * const *p;\n\n" + function[position:]
    source = source[:start] + function + source[end:]
    with open(path, "w", encoding="utf-8", errors="surrogateescape") as stream:
        stream.write(source)
PY
  [[ "$?" -eq 0 ]] || fail "Could not fix SUSFS kallsyms local declaration"
fi

REJECTS=$(find . -name '*.rej' -not -path './.git/*' | wc -l)
[[ "$REJECTS" -eq 0 ]] || fail "SUSFS patch left $REJECTS unresolved reject file(s)"
grep -q 'susfs_def.h' fs/proc/task_mmu.c || fail "task_mmu.c missing SUSFS integration"
if grep -q '^+#define CL_COPY_MNT_NS' "$PATCH_FILE"; then
  grep -q 'define CL_COPY_MNT_NS' fs/namespace.c || fail "namespace.c missing CL_COPY_MNT_NS"
fi
find . -name '*.orig' -not -path './.git/*' -delete 2>/dev/null || true
echo "SUSFS kernel patch applied without unresolved rejects"