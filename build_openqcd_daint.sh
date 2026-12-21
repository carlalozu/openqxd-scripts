#!/bin/bash
# Build openQCD on daint (Alps, GH200) with the CMake presets <x>-daint, run
# the tests, and build and run profiling programs. Daint version of
# build_openqcd.sh.
#
# Usage: bash build_openqcd_daint.sh [--test] [--profile] [--clean] [preset ...] [suite/name ...]
#   --test      run ctest after the build (tests are launched with srun)
#   --profile   also build all profiling programs (target openqcd_profile)
#   --clean     delete the build tree first
#   preset      default: gcc-daint offload-daint quda-daint
#   suite/name  build and run profile/<suite>/<name>.c (e.g. update/time_updates)
#               instead of the tests, with $RUN_ARGS as its arguments
#
# Each preset is built in its own uenv: offload-daint in prgenv-nvfortran (nvc),
# the others in prgenv-gnu. From a login shell the script restarts itself under
# `uenv run` for every preset; inside a uenv (sbatch --uenv, uenv start) it
# builds there, so only the presets of that uenv work. srun gets $SRUN_ARGS
# (e.g. "-A hck -C gpu --reservation=eurohack26" outside of an allocation).
# Programs run with the MPI grid and threads of include/global.h, each process
# on NTHREAD cores and one GPU. Logs: build/<preset>.log and <name>.log.

OPENQCD_DIR=${OPENQCD_DIR:-$SCRATCH/openQCD-2.4}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$SCRIPT_DIR/$(basename "$0")
JOBS=${JOBS:-32}
QUDA_CACHE=$QUDA_RESOURCE_PATH

# uenv image and modules of each preset
uenv_of() {
    case $1 in
    offload*) echo prgenv-nvfortran/25.7:v1 ;;
    *)        echo prgenv-gnu/26.3:v1 ;;
    esac
}
modules_of() {
    case $1 in
    offload*) echo cray-mpich/8.1.32 gcc/13.4.0 nvhpc/25.7 cuda/12.9.0 ;;
    *)        echo gcc cuda cray-mpich ;;
    esac
}

args=("$@")
test=0 profile=0 clean=0 presets=() runs=() targets=()
for arg in "$@"; do
    case $arg in
    --test)    test=1 ;;
    --profile) profile=1 ;;
    --clean)   clean=1 ;;
    -*)        sed -n '2,21s/^# \{0,1\}//p' "$0"; exit 1 ;;
    */*)       runs+=("$arg"); targets+=("profile_${arg%/*}_${arg##*/}") ;;
    *)         presets+=("$arg") ;;
    esac
done
[ ${#presets[@]} -eq 0 ] && presets=(gcc-daint offload-daint quda-daint)
{ [ ${#runs[@]} -eq 0 ] || [ $test = 1 ]; } && targets+=(openqcd_tests)
[ $profile = 1 ] && targets+=(openqcd_profile)

cd "$OPENQCD_DIR" || exit 1

# The daint presets live in the user presets of the source tree
if [ ! -f CMakeUserPresets.json ]; then
    cp "$SCRIPT_DIR/CMakeUserPresets-openqcd-daint.json" CMakeUserPresets.json
elif ! grep -q '"gcc-daint"' CMakeUserPresets.json; then
    echo "$OPENQCD_DIR/CMakeUserPresets.json has no daint presets:" \
         "merge $SCRIPT_DIR/CMakeUserPresets-openqcd-daint.json into it" >&2
    exit 1
fi

# Outside a uenv: one `uenv run` per preset, in which this script is started
# again with only that preset (a login shell, so that `module` is defined)
if [ -z "$UENV_MOUNT_LIST" ]; then
    command -v uenv > /dev/null || { echo "uenv not found: run this on daint" >&2; exit 1; }
    opts=() status=0
    for a in "${args[@]}"; do
        case $a in -*|*/*) opts+=("$a") ;; esac
    done
    for preset in "${presets[@]}"; do
        uenv run --view=modules "$(uenv_of "$preset")" -- \
            bash -l "$SCRIPT" "${opts[@]}" "$preset" || status=1
    done
    exit $status
fi

# MPI processes and OpenMP threads per process
eval "$(awk '/^#define (NPROC|L)[0-3](_TRD)? +[0-9]+/ {print $2 "=" $3}' include/global.h)"
NPROC=$((NPROC0*NPROC1*NPROC2*NPROC3))
NTHREAD=$(((L0*L1*L2*L3)/(L0_TRD*L1_TRD*L2_TRD*L3_TRD)))

# Configures, builds and tests preset $1; sets bdir to its build tree
build() {
    [ $clean = 1 ] && rm -rf "build/$1"
    case $1 in quda*)
        ls "$SCRATCH"/quda-build/lib/libquda.* > /dev/null 2>&1 ||
            { echo "no QUDA in $SCRATCH/quda-build: run build_quda.sh first"; return 1; } ;;
    esac
    # ctest launches the tests as: srun -n NPROC <preflags> ./test
    cmake --preset "$1" -DMPIEXEC_PREFLAGS="-c $NTHREAD $SRUN_ARGS" || return
    bdir=$(sed -n 's/^-- Build files have been written to: //p' "$log" | tail -1)
    case $1 in quda*)
        export QUDA_RESOURCE_PATH=${QUDA_CACHE:-$bdir/quda_cache}
        mkdir -p "$QUDA_RESOURCE_PATH" ;;
    esac
    cmake --build --preset "$1" -j "$JOBS" --target "${targets[@]}" || return
    [ $test = 0 ] || ctest --preset "$1"
}

# Runs program suite/name $2 of preset $1
run() {
    local dir=$bdir/profile/${2%/*} name=${2##*/} gpu=()
    # offload: each process sees only its own GPU (QUDA selects it itself)
    case $1 in offload*)
        gpu=(bash -c 'CUDA_VISIBLE_DEVICES=$SLURM_LOCALID exec "$@"' bash) ;;
    esac
    echo "----- $2 ($NPROC x $NTHREAD, $dir/$name.log)"
    (case $1 in offload*) export OMP_TARGET_OFFLOAD=MANDATORY ;; esac
     cd "$dir" &&
     OMP_NUM_THREADS=$NTHREAD OMP_STACKSIZE=64M OMP_PLACES=cores OMP_PROC_BIND=close \
     srun $SRUN_ARGS -n "$NPROC" -c "$NTHREAD" --cpu-bind=cores \
         "${gpu[@]}" "./$name" $RUN_ARGS > "$name.log" 2>&1)
    local rc=$?
    cat "$dir/$name.log"
    return $rc
}

mkdir -p build
status=0
for preset in "${presets[@]}"; do
    log=build/$preset.log
    # shellcheck disable=SC2046
    if ! module load $(modules_of "$preset") > "$log" 2>&1; then
        echo "===== $preset FAILED: cannot load $(modules_of "$preset")" \
             "(needs uenv $(uenv_of "$preset"))"
        cat "$log"
        status=1
        continue
    fi
    if ! build "$preset" >> "$log" 2>&1; then
        echo "===== $preset FAILED ($OPENQCD_DIR/$log)"
        tail -20 "$log"
        status=1
        continue
    fi
    echo "===== $preset passed ($OPENQCD_DIR/$log)"
    [ $test = 1 ] && grep "tests passed" "$log"
    for r in "${runs[@]}"; do
        run "$preset" "$r" || { echo "----- $r FAILED"; status=1; }
    done
done
exit $status
