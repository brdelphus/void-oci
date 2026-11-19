#!/bin/bash
# publish-oci.sh — upload the built qcow2 to object storage and import it as a
# custom image in every configured OCI profile, then wait until it is AVAILABLE.
#
# Usage: ./scripts/publish-oci.sh [x86_64|aarch64|all] [profile ...]
#   defaults: all arches, every profile found in ~/.oci/config
#
# Nothing is hard-coded: tenancy, namespace and compartment are read from the
# profile itself, the bucket and region are overridable via env.
set -uo pipefail

VOID_OCI_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export HOME="${HOME:-/home/delphus}"
export SUPPRESS_LABEL_WARNING=True

ARCHES="${1:-all}"
shift || true
if [ "$#" -gt 0 ]; then
    PROFILES="$*"
else
    PROFILES=$(grep -oP '^\[\K[^]]+' "$HOME/.oci/config")
fi
BUCKET="${OCI_BUCKET:-void-images}"
REGION="${OCI_REGION:-sa-saopaulo-1}"
DATE_TAG="${OCI_IMAGE_DATE:-$(date +%Y%m%d)}"

[ "$ARCHES" = "all" ] && ARCHES="x86_64 aarch64"

tenancy_of() {
    awk -v p="$1" 'BEGIN{s=0} /^\[/{s=($0=="["p"]")} s&&/^tenancy=/{sub(/^tenancy=/,"");print;exit}' "$HOME/.oci/config"
}

for ARCH in $ARCHES; do
    FILE="$VOID_OCI_DIR/void-oracle-${ARCH}.qcow2"
    [ -f "$FILE" ] || { echo "SKIP $ARCH — $FILE nao existe"; continue; }
    OBJ="void-oracle-${ARCH}.qcow2"
    DISPLAY="void-oci-${ARCH}-${DATE_TAG}"
    echo "== $OBJ ($(du -h "$FILE" | cut -f1)) -> $DISPLAY"

    for P in $PROFILES; do
        TEN=$(tenancy_of "$P")
        [ -n "$TEN" ] || { echo "--- $P: sem tenancy no config, pulando"; continue; }
        NS=$(oci os ns get --profile "$P" --query data --raw-output 2>/dev/null)
        echo "--- $P (ns $NS)"

        echo "    upload -> bucket $BUCKET"
        oci os object put --profile "$P" --bucket-name "$BUCKET" \
            --name "$OBJ" --file "$FILE" --force >/dev/null 2>&1 \
            || { echo "    FALHA no upload"; continue; }

        BODY=$(cat <<JSON
{"compartmentId":"$TEN","displayName":"$DISPLAY","launchMode":"CUSTOM",
 "launchOptions":{"bootVolumeType":"PARAVIRTUALIZED","firmware":"UEFI_64",
 "networkType":"PARAVIRTUALIZED","remoteDataVolumeType":"PARAVIRTUALIZED"},
 "imageSourceDetails":{"sourceType":"objectStorageTuple","objectName":"$OBJ",
 "bucketName":"$BUCKET","namespaceName":"$NS","sourceImageType":"QCOW2"}}
JSON
)
        IMG=$(oci raw-request --profile "$P" --region "$REGION" --http-method POST \
            --target-uri "https://iaas.${REGION}.oraclecloud.com/20160918/images" \
            --request-body "$BODY" 2>/dev/null \
            | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("data",{}).get("id",""))
except Exception: print("")')
        [ -n "$IMG" ] || { echo "    FALHA no import"; continue; }
        echo "    imagem: $IMG"

        if [ "$ARCH" = "aarch64" ]; then SHAPES="VM.Standard.A1.Flex"
        else SHAPES="VM.Standard.E5.Flex VM.Standard.E4.Flex"; fi
        for S in $SHAPES; do
            oci compute image-shape-compatibility-entry add --profile "$P" --region "$REGION" \
                --image-id "$IMG" --shape-name "$S" >/dev/null 2>&1 \
                && echo "    shape ok: $S"
        done

        ST=""
        for i in $(seq 1 60); do
            ST=$(oci compute image get --profile "$P" --region "$REGION" --image-id "$IMG" \
                 --query 'data."lifecycle-state"' --raw-output 2>/dev/null)
            [ "$ST" = "AVAILABLE" ] && break
            [ "$ST" = "DELETED" ] && break
            sleep 20
        done
        echo "    $P/$DISPLAY = $ST"
    done
done
