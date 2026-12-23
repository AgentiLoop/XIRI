#!/bin/zsh
# build.sh name : builds name.c into an IRIX 5.3 program without an IRIX
# compiler. Needs clang with the MIPS target (Homebrew llvm) and an ld.lld
# (LLD=path; Rust's toolchain has one). The functions named in GL and LIBC
# are taken from the guest's own libraries when the program starts.
# To run it: uuencode it, paste that into the guest's serial console, then
# uudecode, chmod 755, and set DISPLAY.
set -e
cd "$(dirname "$0")"; name=$1; out=${OUT:-$(mktemp -d)}
CLANG=${CLANG:-/opt/homebrew/opt/llvm/bin/clang}
if [[ -z $LLD ]]; then
  rust=$(rustc --print sysroot); export DYLD_LIBRARY_PATH=$rust/lib
  LLD=$(print $rust/lib/rustlib/*/bin/gcc-ld/ld.lld)
fi
GL=(winopen RGBmode gconfig clear prefposition noborder foreground finish ortho cpack bgncurve endcurve nurbscurve bgnsurface
    endsurface nurbssurface setnurbsproperty lmdef lmbind lmcolor mmode loadmatrix bgntrim endtrim pwlcurve
    zbuffer zclear czclear zfunction lsetdepth viewport stensize stencil swritemask sclear wmpack zdraw frontbuffer zsource rectcopy
    bgnpolygon endpolygon v3f bgnline endline getgdesc lrectread lrectwrite pixmode scrbox getscrbox rectzoom linewidth bgnpoint endpoint cmov2 charstr)
LIBC=(exit sleep printf fflush open ioctl atoi perror)
cc=($CLANG --target=mips-linux-gnu -mips2 -mabi=32)
stub() { print .text; for f in $@; do print ".globl $f\n.type $f,@function\n$f: nop"; done }
stub $GL > $out/gl.s
{ stub $LIBC; print ".data\n.word _end\n.word __Argc\n.word __Argv\n.globl _environ\n.type _environ,@object\n.size _environ,4\n_environ: .word 0" } > $out/c.s
for f in gl c; do $cc -fPIC -c $out/$f.s -o $out/$f.o; done
$LLD -m elf32btsmip -shared -soname libgl.so $out/gl.o -o $out/libgl.so
$LLD -m elf32btsmip -shared -soname libc.so.1 $out/c.o -o $out/libc.so.1
$cc -mno-abicalls -fno-pic -c start.s -o $out/start.o
$cc -mhard-float -mfp32 -fPIC -O1 -ffreestanding -w -c $name.c -o $out/$name.o
$LLD -m elf32btsmip --hash-style=sysv --image-base=0x400000 -s -e __start -dynamic-linker /usr/lib/libc.so.1 --no-rosegment \
  -E --undefined=_end --export-dynamic-symbol=_end $out/start.o $out/$name.o $out/libgl.so $out/libc.so.1 -o $out/$name 2> /dev/null
# Flags IRIX knows, and no program headers it does not.
python3 - $out/$name <<'P'
import sys, struct
path = sys.argv[1]; data = bytearray(open(path, 'rb').read())
struct.pack_into('>I', data, 36, 0x10000004)
offset, count = struct.unpack_from('>I', data, 28)[0], struct.unpack_from('>H', data, 44)[0]
for index in range(count):
    if struct.unpack_from('>I', data, offset + 32 * index)[0] in (0x6474e551, 0x70000003): struct.pack_into('>I', data, offset + 32 * index, 0)
open(path, 'wb').write(data)
P
print $out/$name
