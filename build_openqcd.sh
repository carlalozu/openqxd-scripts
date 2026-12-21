#!/bin/bash
# Configure and build openQCD with the CMake presets in $OPENQCD_DIR
# (CMakePresets.json, and CMakeUserPresets.json for the paths on this
# machine), and optionally run the unit tests (tests/) with ctest.
#
# Usage: bash build_openqcd.sh [--test] [--profile] [--clean] [preset ...]
#                              [suite/name ...]
#   --test     run ctest after the build (the offload preset also runs
#              tests/openmp_target on the GPU, which the GitHub runners do not have)
#   --profile  also build the profiling programs (target openqcd_profile,
#              executables in build/<preset>/profile/<suite>/)
#   --clean    delete the build tree first
#   presets    default: gcc-geno clang-geno offload-geno quda-geno
#              the geno presets enable OPENQCD_ENABLE_AVX (except offload-geno)
#              cmake --list-presets=all (in $OPENQCD_DIR) lists them all
#   suite/name build only these profiling programs (profile/<suite>/<name>.c,
#              e.g. forces/time_force0) instead of the preset's targets, and
#              run them; implies --profile. With --test the tests are built
#              and run too
#
# A program named as suite/name runs after the build like the tests do: with
# NPROC MPI processes and NTHREAD OpenMP threads (include/global.h), the
# preset's MPIEXEC settings, in <binaryDir>/profile/<suite>/ (where its *.in
# files are). RUN_ARGS is passed to it (e.g. RUN_ARGS="-bc 1", or
# RUN_ARGS="-i 8x8v1.in" for hmc/ym1); its output goes to <name>.log there
# and is printed. For the <x>-geno presets it runs in the environment of
# setup_clang.sh <x> (next to this script), which e.g. puts ptxas on the PATH
# for offload-geno (the device code is compiled at startup).
#
# In the presets with OPENQCD_ENABLE_QUDA, QUDA caches its tuned kernel
# parameters in $QUDA_RESOURCE_PATH, by default <binaryDir>/quda_cache (one
# per preset, as the tuning depends on the build), for the tests and the
# profiling programs alike. --clean deletes it with the build tree.
#
# The lattice and process grid are those in include/global.h. Build trees go
# to $OPENQCD_DIR/build/<preset> and logs to $OPENQCD_DIR/build/<preset>.log.

OPENQCD_DIR=${OPENQCD_DIR:-$SCRATCH/openQCD-2.4}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
JOBS=${JOBS:-$(nproc)}
CUDA_VISIBLE_DEVICES=$((OMPI_COMM_WORLD_LOCAL_RANK))

test=0
profile=0
clean=0
presets=()
programs=()
runs=()
for arg in "$@"; do
    case $arg in
    --test)    test=1 ;;
    --profile) profile=1 ;;
    --clean)   clean=1 ;;
    -*)        sed -n '2,37s/^# \{0,1\}//p' "$0"; exit 1 ;;
    */*)       programs+=("profile_${arg%/*}_${arg##*/}"); runs+=("$arg") ;;
    *)         presets+=("$arg") ;;
    esac
done
[ ${#presets[@]} -eq 0 ] && presets=(gcc-geno clang-geno offload-geno quda-geno)
if [ ${#programs[@]} -gt 0 ]; then
    profile=1
elif [ $profile = 1 ]; then
    programs=(openqcd_profile)
fi

cd "$OPENQCD_DIR" || exit 1

# Process grid and threads per process, as tests/CMakeLists.txt computes them
eval "$(awk '/^#define (NPROC|L)[0-3](_TRD)? +[0-9]+/ {print $2 "=" $3}' include/global.h)"
NPROC=$((NPROC0*NPROC1*NPROC2*NPROC3))
NTHREAD=$(((L0*L1*L2*L3)/(L0_TRD*L1_TRD*L2_TRD*L3_TRD)))

# Value of a variable in the CMake cache of the build tree $1
cache_var() {
    sed -n "s/^$2:[A-Z]*=//p" "$1/CMakeCache.txt"
}

# Whether the CMake boolean variable $2 is on in the build tree $1
cache_on() {
    case $(cache_var "$1" "$2") in ON|on|TRUE|true|YES|yes|Y|1) return 0 ;; esac
    return 1
}

# Runs the profiling program suite/name of preset $1 with build tree $2, like
# ctest runs a test
run_program() {
    preset=$1 bdir=$2 suite=${3%/*} name=${3##*/}
    dir=$bdir/profile/$suite
    mpiexec=$(cache_var "$bdir" MPIEXEC_EXECUTABLE)
    env=(OMP_NUM_THREADS="$NTHREAD" OMP_STACKSIZE=64M)
    cache_on "$bdir" OPENQCD_ENABLE_OPENMP_OFFLOAD &&
        env+=(OMP_TARGET_OFFLOAD=MANDATORY)
    echo "----- $suite/$name ($NPROC x $NTHREAD, $dir/$name.log)"
    (case $preset in
     *-geno) source "$SCRIPT_DIR/setup_clang.sh" "${preset%-geno}" > /dev/null ;;
     esac
     cd "$dir" &&
     env "${env[@]}" ${mpiexec:-mpirun} $(cache_var "$bdir" MPIEXEC_NUMPROC_FLAG) \
         "$NPROC" $(cache_var "$bdir" MPIEXEC_PREFLAGS) "./$name" \
         $(cache_var "$bdir" MPIEXEC_POSTFLAGS) $RUN_ARGS > "$name.log" 2>&1)
    rc=$?
    cat "$dir/$name.log"
    [ $rc = 0 ] || echo "----- $suite/$name FAILED (exit code $rc)"
    return $rc
}

run_preset() {
    preset=$1
    [ $clean = 1 ] && rm -rf "build/$preset"
    cmake --preset "$preset" &&
    # The preset's binaryDir (CMakeUserPresets.json may move it away from
    # build/<preset>), as cmake reported it when configuring
    bdir=$(sed -n 's/^-- Build files have been written to: //p' "$log" | tail -1) &&
    if cache_on "$bdir" OPENQCD_ENABLE_QUDA; then
        export QUDA_RESOURCE_PATH=${quda_resource_path:-$bdir/quda_cache}
        mkdir -p "$QUDA_RESOURCE_PATH"
    fi &&
    # Skip the preset's own targets (the tests) when only specific profiling
    # programs were asked for and the tests are not run
    if [ $test = 1 ] || [ $profile = 0 ] || [ "${programs[*]}" = openqcd_profile ]; then
        cmake --build --preset "$preset" -j "$JOBS"
    fi &&
    if [ $profile = 1 ]; then
        cmake --build --preset "$preset" -j "$JOBS" --target "${programs[@]}"
    fi &&
    if [ $test = 1 ]; then ctest --preset "$preset"; fi
}

mkdir -p build
quda_resource_path=$QUDA_RESOURCE_PATH
status=0
summary=""
for preset in "${presets[@]}"; do
    echo "===== $preset"
    log=$OPENQCD_DIR/build/$preset.log
    # run_preset sets bdir, and QUDA_RESOURCE_PATH if the preset uses QUDA
    bdir=
    if [ -n "$quda_resource_path" ]; then
        export QUDA_RESOURCE_PATH=$quda_resource_path
    else
        unset QUDA_RESOURCE_PATH
    fi
    if run_preset "$preset" > "$log" 2>&1; then
        result=passed
    else
        result=FAILED
        status=1
    fi
    if [ $test = 1 ]; then
        grep -E "tests passed|tests failed|\*\*\*Failed|Error" "$log" | tail -20
    elif [ $result = FAILED ]; then
        tail -20 "$log"
    fi
    summary+="$(printf '%-14s %s (%s)' "$preset" $result "$log")"$'\n'
    [ $result = passed ] || continue
    for run in "${runs[@]}"; do
        if run_program "$preset" "$bdir" "$run"; then
            result=passed
        else
            result=FAILED
            status=1
        fi
        summary+="$(printf '  %-12s %s (%s)' "$run" $result \
                    "$bdir/profile/${run%/*}/${run##*/}.log")"$'\n'
    done
done

echo
echo "===== summary"
printf '%s' "$summary"
exit $status
