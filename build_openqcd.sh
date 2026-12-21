#!/bin/bash
# Build openQCD with the CMake presets in $OPENQCD_DIR, run the tests, and
# build and run profiling programs.
#
# Usage: bash build_openqcd.sh [--test] [--profile] [--clean] [preset ...] [suite/name ...]
#   --test      run ctest after the build
#   --profile   also build all profiling programs (target openqcd_profile)
#   --clean     delete the build tree first
#   preset      default: gcc-geno clang-geno offload-geno quda-geno
#   suite/name  build and run profile/<suite>/<name>.c (e.g. update/time_updates)
#               instead of the tests, with $RUN_ARGS as its arguments
#
# Programs run with the MPI grid and threads of include/global.h, each process
# on NTHREAD cores and one GPU. Logs: build/<preset>.log and <name>.log.

OPENQCD_DIR=${OPENQCD_DIR:-$SCRATCH/openQCD-2.4}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
JOBS=${JOBS:-$(nproc)}
QUDA_CACHE=$QUDA_RESOURCE_PATH

test=0 profile=0 clean=0 presets=() runs=() targets=()
for arg in "$@"; do
    case $arg in
    --test)    test=1 ;;
    --profile) profile=1 ;;
    --clean)   clean=1 ;;
    -*)        sed -n '2,14s/^# \{0,1\}//p' "$0"; exit 1 ;;
    */*)       runs+=("$arg"); targets+=("profile_${arg%/*}_${arg##*/}") ;;
    *)         presets+=("$arg") ;;
    esac
done
[ ${#presets[@]} -eq 0 ] && presets=(gcc-geno clang-geno offload-geno quda-geno)
{ [ ${#runs[@]} -eq 0 ] || [ $test = 1 ]; } && targets+=(openqcd_tests)
[ $profile = 1 ] && targets+=(openqcd_profile)

cd "$OPENQCD_DIR" || exit 1

# MPI processes and OpenMP threads per process
eval "$(awk '/^#define (NPROC|L)[0-3](_TRD)? +[0-9]+/ {print $2 "=" $3}' include/global.h)"
NPROC=$((NPROC0*NPROC1*NPROC2*NPROC3))
NTHREAD=$(((L0*L1*L2*L3)/(L0_TRD*L1_TRD*L2_TRD*L3_TRD)))

# Configures, builds and tests preset $1; sets bdir to its build tree
build() {
    [ $clean = 1 ] && rm -rf "build/$1"
    cmake --preset "$1" || return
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
        gpu=(sh -c 'CUDA_VISIBLE_DEVICES=$OMPI_COMM_WORLD_LOCAL_RANK exec "$@"' sh) ;;
    esac
    echo "----- $2 ($NPROC x $NTHREAD, $dir/$name.log)"
    (case $1 in *-geno) source "$SCRIPT_DIR/setup_clang.sh" "${1%-geno}" > /dev/null ;; esac
     case $1 in offload*) export OMP_TARGET_OFFLOAD=MANDATORY ;; esac
     cd "$dir" &&
     OMP_NUM_THREADS=$NTHREAD OMP_STACKSIZE=64M \
     mpirun -n "$NPROC" --map-by slot:PE="$NTHREAD" --bind-to core \
         "${gpu[@]}" "./$name" $RUN_ARGS > "$name.log" 2>&1)
    local rc=$?
    cat "$dir/$name.log"
    return $rc
}

mkdir -p build
status=0
for preset in "${presets[@]}"; do
    log=build/$preset.log
    if ! build "$preset" > "$log" 2>&1; then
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
