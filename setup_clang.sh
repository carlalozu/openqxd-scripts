# Source this file to get the environment the openQCD CMake presets set on
# geno (CMakePresets.json + the user presets in $OPENQCD_DIR), so the test
# executables can be run by hand (mpiexec ./checkN ...) outside of ctest.
#
# Usage: source env_openqcd_geno.sh <gcc|clang|offload|quda>
#
# Sets OMPI_CC, PATH, LD_LIBRARY_PATH (and LLVM_HOME, CLANG_FIXES for the
# clang presets) as the corresponding <preset>-geno does, and OPENQCD_BUILD to
# that preset's build tree. Sourcing it again with another preset switches
# cleanly: PATH and LD_LIBRARY_PATH are rebuilt from their values before the
# first source, not appended to again.

if ! (return 0 2>/dev/null); then
    echo "env_openqcd_geno.sh must be sourced: source $0 <gcc|clang|offload|quda>" >&2
    exit 1
fi

_openqcd_env() {
    local preset=$1
    local llvm_home=/scratch/calopez/clang+llvm-18.1.8-x86_64-linux-gnu-ubuntu-18.04
    local clang_fixes=/scratch/calopez/clang-fixes

    case $preset in
    gcc|clang|offload|quda) ;;
    *)
        echo "usage: source env_openqcd_geno.sh <gcc|clang|offload|quda>" >&2
        return 1 ;;
    esac

    # Remember the environment before the first source, so switching presets
    # (or sourcing twice) does not stack PATH entries.
    if [ -z "${_OPENQCD_ORIG_SET:-}" ]; then
        export _OPENQCD_ORIG_PATH=$PATH
        export _OPENQCD_ORIG_LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-}
        export _OPENQCD_ORIG_SET=1
    fi
    export PATH=$_OPENQCD_ORIG_PATH
    export LD_LIBRARY_PATH=$_OPENQCD_ORIG_LD_LIBRARY_PATH
    unset LLVM_HOME CLANG_FIXES

    case $preset in
    gcc|quda)
        # gcc-geno, quda-geno: inherit "gcc"
        export OMPI_CC=gcc
        ;;
    clang|offload)
        # llvm18-geno (wins over "clang"/"offload" since it is listed first)
        export LLVM_HOME=$llvm_home
        export CLANG_FIXES=$clang_fixes
        export OMPI_CC=$LLVM_HOME/bin/clang
        # The preset replaces LD_LIBRARY_PATH; here it is prepended instead, so
        # the cray-mpich/cuda libraries from the modules stay visible.
        export LD_LIBRARY_PATH=$CLANG_FIXES/tinfo:$LLVM_HOME/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
        if [ "$preset" = offload ]; then
            # offload-geno overrides PATH: ptxas is needed at run time
            # (-fopenmp-target-jit compiles the device code at startup)
            export PATH=$LLVM_HOME/bin:/usr/local/cuda/bin:$PATH
        else
            export PATH=$LLVM_HOME/bin:$PATH
        fi
        ;;
    esac

    export OPENQCD_DIR=${OPENQCD_DIR:-$SCRATCH/openQCD-2.4}
    export OPENQCD_BUILD=$OPENQCD_DIR/build/$preset-geno

    echo "openQCD env: $preset-geno"
    echo "  OMPI_CC=$OMPI_CC"
    [ -n "${LLVM_HOME:-}" ] && echo "  LLVM_HOME=$LLVM_HOME"
    echo "  OPENQCD_BUILD=$OPENQCD_BUILD"
    [ -d "$OPENQCD_BUILD" ] || echo "  (build tree not there yet: cmake --preset $preset-geno)"
    return 0
}

_openqcd_env "$@"
