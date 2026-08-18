#!/usr/bin/env bash
# Submit an ORCA input to ETH Euler with conservative defaults.
#
# This is a submission wrapper, so invoke it directly (or with bash), not with
# `sbatch`. It submits an internal worker step after parsing the options.

set -euo pipefail

DEFAULT_CPUS=1
DEFAULT_TIME="01:00:00"
DEFAULT_MEM_PER_CPU=4000
DEFAULT_TMP_MB=10000
DEFAULT_ACCOUNT="es_reiher_erc"
DEFAULT_STACK_MODULE="stack/2024-06"
DEFAULT_MPI_MODULE="openmpi/4.1.6"
DEFAULT_ORCA_MODULE="orca/6.1.0"
MEMORY_HEADROOM_PERCENT=20

usage() {
  cat <<'EOF'
Usage:
  submit_orca.sh [options] INPUT.inp

Conservative defaults:
  --cpus 1 --time 01:00:00 --mem-per-cpu 4000 --tmp 10000

Options:
  -n, --cpus N             Number of Slurm tasks / ORCA MPI ranks.
  -t, --time TIME          Walltime, e.g. 01:00:00 or 1-00:00:00.
  -m, --mem-per-cpu MB     Slurm memory per task in MB.
      --tmp MB             Node-local scratch request in MB.
  -A, --account NAME       Slurm account (default: es_reiher_erc).
  -J, --job-name NAME      Job name (default: input filename stem).
      --stack-module MOD   Euler stack module (default: stack/2024-06).
      --mpi-module MOD     MPI module (default: openmpi/4.1.6).
      --orca-module MOD    ORCA module (default: orca/6.1.0).
      --from-input         Read nprocs from %pal and memory from %maxcore.
                           Slurm memory gets 20% headroom above %maxcore.
                           Explicit --cpus/--mem-per-cpu values take priority.
      --dry-run            Print the sbatch command without submitting.
  -h, --help               Show this help.

Examples:
  bash submit_orca.sh job.inp
  bash submit_orca.sh --from-input --time 24:00:00 job.inp
  bash submit_orca.sh -n 8 -m 4000 -t 12:00:00 job.inp

The wrapper never modifies INPUT.inp. If explicitly requested Slurm resources
differ from %pal or %maxcore, it prints a notice but leaves the choice to you.
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 2
}

is_positive_integer() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

read_nprocs() {
  awk '
    BEGIN { in_pal = 0 }
    {
      for (i = 1; i <= NF; i++) {
        token = tolower($i)
        if (token == "%pal") in_pal = 1
        if (in_pal && token == "nprocs" && (i + 1) <= NF && $(i + 1) ~ /^[0-9]+$/) {
          print $(i + 1)
          exit
        }
        if (in_pal && token == "end") in_pal = 0
      }
    }
  ' "$1"
}

read_maxcore() {
  awk '
    tolower($1) == "%maxcore" && $2 ~ /^[0-9]+$/ {
      print $2
      exit
    }
  ' "$1"
}

copy_orca_results() {
  set +e
  shopt -s nullglob
  local result
  local results=(
    "$WORK_DIR/$BASE".xyz
    "$WORK_DIR/$BASE".*.xyz
    "$WORK_DIR/$BASE"_*.xyz
    "$WORK_DIR/$BASE".gbw
    "$WORK_DIR/$BASE".hess
    "$WORK_DIR/$BASE".trj
    "$WORK_DIR/$BASE".allxyz
    "$WORK_DIR/$BASE".interp
    "$WORK_DIR/$BASE".property.txt
    "$WORK_DIR/$BASE".engrad
    "$WORK_DIR/$BASE".*.dat
  )
  for result in "${results[@]}"; do
    [[ -f "$result" ]] && cp -f -- "$result" "$INPUT_DIR/"
  done
}

run_orca_job() {
  local input_abs="$1"
  local stack_module="$2"
  local mpi_module="$3"
  local orca_module="$4"

  INPUT_DIR="$(dirname -- "$input_abs")"
  local input_name
  input_name="$(basename -- "$input_abs")"
  BASE="${input_name%.inp}"

  module purge
  module load "$stack_module"
  module load "$mpi_module"
  module load "$orca_module"

  local mpirun_bin
  mpirun_bin="$(command -v mpirun)" || die "mpirun was not provided by $mpi_module"

  local orca_bin
  orca_bin="$(command -v orca)" || die "the ORCA executable was not provided by $orca_module"
  local version_text
  version_text="$($orca_bin --version 2>&1 || true)"
  case "$version_text" in
    *ORCA*|*Orca*|*orca*) ;;
    *) die "'$orca_bin' does not appear to be the ORCA quantum-chemistry executable" ;;
  esac
  printf 'ORCA executable: %s\nMPI launcher: %s\n' "$orca_bin" "$mpirun_bin"

  local scratch_root="${TMPDIR:-/tmp}"
  WORK_DIR="${scratch_root%/}/${BASE}.${SLURM_JOB_ID:-manual}"
  mkdir -p -- "$WORK_DIR"

  cp -- "$input_abs" "$WORK_DIR/$input_name"
  shopt -s nullglob
  local dependency
  for dependency in "$INPUT_DIR"/*.xyz "$INPUT_DIR"/*.gbw "$INPUT_DIR"/*.hess; do
    cp -f -- "$dependency" "$WORK_DIR/"
  done
  shopt -u nullglob

  trap copy_orca_results EXIT
  cd -- "$WORK_DIR"

  "$orca_bin" "$input_name" > "$INPUT_DIR/$BASE.out"
}

if [[ "${1:-}" == "--internal-run" ]]; then
  [[ $# -eq 5 ]] || die "invalid internal invocation"
  run_orca_job "$2" "$3" "$4" "$5"
  exit 0
fi

[[ -z "${SLURM_JOB_ID:-}" ]] || die "invoke this wrapper directly, not through sbatch"

CPUS=$DEFAULT_CPUS
WALLTIME=$DEFAULT_TIME
MEM_PER_CPU=$DEFAULT_MEM_PER_CPU
TMP_MB=$DEFAULT_TMP_MB
ACCOUNT=$DEFAULT_ACCOUNT
STACK_MODULE=$DEFAULT_STACK_MODULE
MPI_MODULE=$DEFAULT_MPI_MODULE
ORCA_MODULE=$DEFAULT_ORCA_MODULE
JOB_NAME=""
INPUT=""
FROM_INPUT=false
DRY_RUN=false
CPUS_EXPLICIT=false
MEM_EXPLICIT=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--cpus)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CPUS="$2"
      CPUS_EXPLICIT=true
      shift 2
      ;;
    -t|--time)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      WALLTIME="$2"
      shift 2
      ;;
    -m|--mem-per-cpu)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      MEM_PER_CPU="$2"
      MEM_EXPLICIT=true
      shift 2
      ;;
    --tmp)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      TMP_MB="$2"
      shift 2
      ;;
    -A|--account)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      ACCOUNT="$2"
      shift 2
      ;;
    -J|--job-name)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      JOB_NAME="$2"
      shift 2
      ;;
    --stack-module)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      STACK_MODULE="$2"
      shift 2
      ;;
    --orca-module)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      ORCA_MODULE="$2"
      shift 2
      ;;
    --mpi-module)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      MPI_MODULE="$2"
      shift 2
      ;;
    --from-input)
      FROM_INPUT=true
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      [[ $# -eq 1 ]] || die "exactly one input file is required after --"
      INPUT="$1"
      shift
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      [[ -z "$INPUT" ]] || die "only one input file may be submitted at a time"
      INPUT="$1"
      shift
      ;;
  esac
done

[[ -n "$INPUT" ]] || die "an ORCA .inp file is required"
[[ -f "$INPUT" ]] || die "input file not found: $INPUT"
[[ "$INPUT" == *.inp ]] || die "input file must end in .inp"

INPUT_DIR="$(cd -- "$(dirname -- "$INPUT")" && pwd -P)"
INPUT_ABS="$INPUT_DIR/$(basename -- "$INPUT")"
BASE="$(basename -- "${INPUT%.inp}")"

INPUT_NPROCS="$(read_nprocs "$INPUT_ABS")"
INPUT_MAXCORE="$(read_maxcore "$INPUT_ABS")"

if $FROM_INPUT; then
  [[ -n "$INPUT_NPROCS" ]] || die "--from-input requested, but no literal nprocs value was found in %pal"
  [[ -n "$INPUT_MAXCORE" ]] || die "--from-input requested, but no literal %maxcore value was found"
  $CPUS_EXPLICIT || CPUS="$INPUT_NPROCS"
  if ! $MEM_EXPLICIT; then
    MEM_PER_CPU=$(( (INPUT_MAXCORE * (100 + MEMORY_HEADROOM_PERCENT) + 99) / 100 ))
  fi
fi

is_positive_integer "$CPUS" || die "--cpus must be a positive integer"
is_positive_integer "$MEM_PER_CPU" || die "--mem-per-cpu must be a positive integer in MB"
is_positive_integer "$TMP_MB" || die "--tmp must be a positive integer in MB"
[[ "$WALLTIME" =~ ^([0-9]+-)?[0-9]{1,2}:[0-9]{2}:[0-9]{2}$ ]] || die "--time must look like HH:MM:SS or D-HH:MM:SS"
[[ "$ACCOUNT" =~ ^[A-Za-z0-9._+-]+$ ]] || die "account contains unsupported characters"
[[ "$STACK_MODULE" =~ ^[A-Za-z0-9._/+:-]+$ ]] || die "stack module contains unsupported characters"
[[ "$MPI_MODULE" =~ ^[A-Za-z0-9._/+:-]+$ ]] || die "MPI module contains unsupported characters"
[[ "$ORCA_MODULE" =~ ^[A-Za-z0-9._/+:-]+$ ]] || die "ORCA module contains unsupported characters"

if [[ -z "$JOB_NAME" ]]; then
  JOB_NAME="${BASE//[^A-Za-z0-9._-]/_}"
fi
[[ "$JOB_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "job name contains unsupported characters"

if [[ -n "$INPUT_NPROCS" && "$INPUT_NPROCS" -ne "$CPUS" ]]; then
  printf 'NOTICE: input %%pal requests %s ranks, while Slurm will request %s tasks.\n' "$INPUT_NPROCS" "$CPUS" >&2
fi
if [[ -n "$INPUT_MAXCORE" && "$INPUT_MAXCORE" -ge "$MEM_PER_CPU" ]]; then
  printf 'NOTICE: input %%maxcore is %s MB, while Slurm memory per task is %s MB.\n' "$INPUT_MAXCORE" "$MEM_PER_CPU" >&2
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT_PATH="$SCRIPT_DIR/$(basename -- "${BASH_SOURCE[0]}")"

SBATCH_CMD=(
  sbatch
  --parsable
  "--account=$ACCOUNT"
  "--job-name=$JOB_NAME"
  --nodes=1
  "--ntasks=$CPUS"
  --cpus-per-task=1
  "--mem-per-cpu=${MEM_PER_CPU}M"
  "--tmp=$TMP_MB"
  "--time=$WALLTIME"
  "--chdir=$INPUT_DIR"
  "--output=$INPUT_DIR/$BASE.slurm-%j.out"
  "--error=$INPUT_DIR/$BASE.slurm-%j.err"
  "$SCRIPT_PATH"
  --internal-run "$INPUT_ABS" "$STACK_MODULE" "$MPI_MODULE" "$ORCA_MODULE"
)

printf 'ORCA input: %s\n' "$INPUT_ABS"
printf 'Resources: %s task(s), %s MB/task, %s walltime, %s MB scratch\n' "$CPUS" "$MEM_PER_CPU" "$WALLTIME" "$TMP_MB"

if $DRY_RUN; then
  printf 'Command: '
  printf '%q ' "${SBATCH_CMD[@]}"
  printf '\n'
  exit 0
fi

command -v sbatch >/dev/null 2>&1 || die "sbatch is not available; run this script on Euler"
JOB_ID="$("${SBATCH_CMD[@]}")"
printf 'Submitted Slurm job %s\n' "$JOB_ID"
