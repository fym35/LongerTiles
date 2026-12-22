#!/usr/bin/env bash
set -Eeuo pipefail

# Set defaults
MEMORY="${MEMORY:-$(($(getconf _PHYS_PAGES) * $(getconf PAGE_SIZE) / 1024 / 1024 / 2))M}"

# Fetch args
MAX_DEPTH=""
PATH_ARG=""
MODE=""
EXCLUDE=""
TEST=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -m|--memory)
            MEMORY="$2"
            shift 2
            ;;
        -m=*|--memory=*)
            MEMORY="${1#*=}"
            shift
            ;;
        -d|--max-depth)
            MAX_DEPTH="$2"
            shift 2
            ;;
        -d=*|--max-depth=*)
            MAX_DEPTH="${1#*=}"
            shift
            ;;
        -e|--exclude)
            EXCLUDE="$2"
            shift 2
            ;;
        -e=*|--exclude=*)
            EXCLUDE="${1#*=}"
            shift
            ;;
        -t|--test)
            TEST=1
            shift
            ;;
        -*)
            echo "Unknown option: $1"
            exit 1
            ;;
        *)
            if [[ -z "$PATH_ARG" ]]; then
                PATH_ARG="$1"
            elif [[ -z "$MODE" ]]; then
                MODE="$1"
            else
                echo "Unexpected argument: $1"
                exit 1
            fi
            shift
            ;;
    esac
done

# Validate args
if [[ -z "$PATH_ARG" || -z "$MODE" ]]; then
    cat <<EOF

Usage:
  $(basename "$0") <path> <mode> [options]

Modes:
  single       Process path as single region
  recursive    Process all sub-regions under path recursively

Options:
  -m, --memory <size>
      RAM allocation given to Planetiler
      Default: system RAM / 2

  -d, --max-depth <n>
      Maximum recursion depth (only recursive mode)

  -e, --exclude <regions>
      Semicolon-separated list of full region paths to exclude from processing

  -t, --test
      Dry run mode. Prints all regions that would be processed without generating any output.

EOF
    exit 1
fi

case "$MODE" in
    single|recursive)
        ;;
    *)
        echo "Error: invalid mode '$MODE'"
        echo "Valid modes are: single, subreg, recursive"
        exit 1
        ;;
esac

if [[ -n "$MAX_DEPTH" ]]; then
    if ! [[ "$MAX_DEPTH" =~ ^[0-9]+$ ]]; then
        echo "Error: --max-depth must be a non-negative integer"
        exit 1
    fi
fi

if [[ -n "$MAX_DEPTH" && "$MODE" != "recursive" ]]; then
    echo "Warning: --max-depth can only work with recursive, ignoring..."
fi

echo "Processing path '$PATH_ARG' in $MODE mode with $MEMORY memory allocated..."

# Define functions
system_path() {
  local input="$1"
  echo "${input//\/\//\/}"
}

should_skip() {
  local path="$1"

  [[ -z "$EXCLUDE" ]] && return 1

  IFS=';' read -ra EXCL <<< "$EXCLUDE"
  for ex in "${EXCL[@]}"; do
    [[ "$path" == *"$ex"* ]] && return 0
  done

  return 1
}

single_planet() {
    if [[ "$TEST" == "1" ]]; then
        return 0
    fi

    mkdir -p "./data/osm/planet"
    wget "https://planet.openstreetmap.org/pbf/planet-latest.osm.pbf" -O "./data/osm/planet.osm.pbf"

    while IFS= read -r REG; do
      mkdir -p "./work/poly"
      wget "https://download.geofabrik.de/$REG.poly" -O "./work/poly/$REG.poly"

      mkdir -p "./work/contours/$REG"
      pyhgtmap \
        --polygon="./work/poly/$REG.poly" \
        --step=100 \
        --hgtdir=work/hgt \
        --sources=view1,view3 \
        --simplifyContoursEpsilon=0.001 \
        -j$(nproc --all) \
        --max-nodes-per-tile=0 \
        --output-prefix="./work/contours/$REG/con"

      mv "./work/contours/$REG"/con* "./data/contours/osm/$REG.osm"

      "$OSMIUM" export ./data/contours/osm/$REG.osm \
        -o ./data/contours/geojson/$REG.geojson \
        --overwrite
    done < <(fetch_path "planet")
    fetch_path "planet" | awk '{print "./data/contours/geojson/" $0 ".geojson"}' | xargs "$OSMIUM" merge -o ./data/contours/geojson/planet.geojson

    java -Xmx"$MEMORY" \
      -jar ./bin/planetiler.jar schema.yml \
      --download \
      --osm_file="./data/osm/planet.osm.pbf" \
      --contour_file="./data/contours/geojson/planet.geojson" \
      --output="./out/planet.mbtiles" \
      --simplify-tolerance-at-max-zoom=0 \
      --simplify-tolerance=0
}

generate_region() {
  local PATH_ARG="$1"
  local MEMORY="$2"

  PATH_ARG="${PATH_ARG%//}"

  if should_skip "$(system_path "${PATH_ARG}")"; then
    echo "Skipping excluded region: $(system_path "${PATH_ARG}")"
    return 0
  fi

  echo "Generating region: $(system_path "${PATH_ARG}")"

  if [[ "$TEST" == "1" ]]; then
     return 0
  fi

  mkdir -p "./work/poly/$(system_path "${PATH_ARG%//*}")"
  wget "https://download.geofabrik.de/$(system_path "${PATH_ARG}").poly" -O "./work/poly/$(system_path "${PATH_ARG}").poly"

  REGION="$(system_path "${PATH_ARG}")"
  GEOJSON="./data/contours/geojson/${REGION}.geojson"

  mkdir -p "$(dirname "$GEOJSON")"

  if [[ "/${REGION}/" == *"/antarctica/"* ]]; then
    echo "Antarctica detected - skipping contour generation."
    printf '{"type":"FeatureCollection","features":[]}\n' > "$GEOJSON"
  else
    mkdir -p "./work/contours/${REGION}"

    pyhgtmap \
      --polygon="./work/poly/${REGION}.poly" \
      --step=100 \
      --hgtdir=work/hgt \
      --sources=view1,view3 \
      --simplifyContoursEpsilon=0.001 \
      -j$(nproc --all) \
      --max-nodes-per-tile=0 \
      --output-prefix="./work/contours/${REGION}/con"

    mkdir -p "./data/contours/osm/$(dirname "$REGION")"

    mv "./work/contours/${REGION}"/con* \
      "./data/contours/osm/${REGION}.osm"

    "$OSMIUM" export "./data/contours/osm/${REGION}.osm" \
      -o "$GEOJSON" \
      --overwrite
  fi

  mkdir -p "./data/contours/geojson/$(system_path "${PATH_ARG%//*}")"
  "$OSMIUM" export ./data/contours/osm/$(system_path "${PATH_ARG}").osm \
    -o ./data/contours/geojson/$(system_path "${PATH_ARG}").geojson \
    --overwrite

  mkdir -p "./out/$(system_path "${PATH_ARG%//*}")"

  mkdir -p "./data/osm/$(system_path "${PATH_ARG%//*}")"
  wget "$(
    curl -s https://download.geofabrik.de/index-v1-nogeom.json |
    jq -r --arg pid "${PATH_ARG##*//}" --arg parent "$(awk -F/ '{print $(NF-1)}' <<< "$(system_path "${PATH_ARG}")")" '
      .. | objects
      | select(.id? == $pid and .parent? == $parent)
      | .urls.pbf
     '
  )" -O "./data/osm/$(system_path "${PATH_ARG}").osm.pbf"

  java -Xmx"$MEMORY" \
    -jar ./bin/planetiler.jar schema.yml \
    --download \
    --osm_file="./data/osm/$(system_path "${PATH_ARG}").osm.pbf" \
    --contour_file="./data/contours/geojson/$(system_path "${PATH_ARG}").geojson" \
    --output="./out/$(system_path "${PATH_ARG}").mbtiles" \
    --no-simplify \
    --simplify-tolerance-at-max-zoom=0 \
    --no-feature-merge \
    --simplify-tolerance=0
}

fetch_path() {
    local PATH_ARG="$1"
    curl -s https://download.geofabrik.de/index-v1-nogeom.json | jq -r --arg pid "${PATH_ARG##*//}" '
    .features[]
    | select(
        if ($pid == "" or $pid == "planet") then
            .properties.parent == null
        else
            .properties.parent == $pid
        end
        )
    | .properties.id
    '
}

all_path() {
    local PATH_ARG="$1"
    local DEPTH="${2:-0}"

    if [ "$PATH_ARG" = "planet" ]; then
        PATH_ARG=""
    fi

    SUBS=$(fetch_path "$PATH_ARG")

    if [[ -z "$SUBS" ]]; then
        while IFS= read -r REG; do
            generate_region "$PATH_ARG" "$MEMORY"
        done <<< "$SUBS"
    elif [[ -n "$MAX_DEPTH" &&  "$DEPTH" -ge "$MAX_DEPTH" ]]; then
        generate_region "$PATH_ARG" "$MEMORY"
    else
        while IFS= read -r REG; do
            if [[ -n "$PATH_ARG" ]]; then
                all_path "$PATH_ARG//$REG" "$((DEPTH + 1))"
            else
                all_path "$REG" "$((DEPTH + 1))"
            fi
        done <<< "$SUBS"
    fi
}

# Prepare environment
if [ ! -f ./bin/planetiler.jar ]; then
    mkdir -p ./bin
    wget -O ./bin/planetiler.jar https://github.com/onthegomap/planetiler/releases/latest/download/planetiler.jar
fi

VENV_DIR="./venv"
if [ ! -d "$VENV_DIR" ]; then
    python3 -m venv "$VENV_DIR"
    . "$VENV_DIR/bin/activate"
    pip install --upgrade pip
    pip install pyhgtmap
    source "$VENV_DIR/bin/activate"
else
    source "$VENV_DIR/bin/activate"
fi

# Osmium / micromamba environment
TOOLS_DIR="./tools"
MAMBA_BIN="$TOOLS_DIR/bin/micromamba"
MAMBA_ROOT="$TOOLS_DIR/mamba"
OSMIUM_ENV="$TOOLS_DIR/osmium"
OSMIUM="$OSMIUM_ENV/bin/osmium"

mkdir -p "$TOOLS_DIR/bin"

# Detect architecture
case "$(uname -m)" in
    x86_64)
        MAMBA_PLATFORM="linux-64"
        ;;
    aarch64|arm64)
        MAMBA_PLATFORM="linux-aarch64"
        ;;
    *)
        echo "Unsupported architecture: $(uname -m)"
        exit 1
        ;;
esac

# Install micromamba
if [[ ! -x "$MAMBA_BIN" ]]; then
    echo "Installing micromamba..."

    curl -Ls "https://micro.mamba.pm/api/micromamba/$MAMBA_PLATFORM/latest" \
        | tar -xj -C "$TOOLS_DIR" bin/micromamba
fi

export MAMBA_ROOT_PREFIX="$MAMBA_ROOT"

# Install Osmium
if [[ ! -x "$OSMIUM" ]]; then
    echo "Installing osmium-tool..."

    "$MAMBA_BIN" create -y \
        -p "$OSMIUM_ENV" \
        -c conda-forge \
        --strict-channel-priority \
        --yes \
        osmium-tool
fi

# Generate
if [ "$MODE" == "single" ]; then
    if [ "$PATH_ARG" = "planet" ]; then
        single_planet
        exit 0
    fi
    generate_region "${PATH_ARG//\//\/\/}" "$MEMORY"
    exit 0
elif [[ "$MODE" == "recursive" ]]; then
    all_path "${PATH_ARG//\//\/\/}"
fi
