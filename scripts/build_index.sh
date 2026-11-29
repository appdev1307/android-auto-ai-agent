#!/usr/bin/env bash
# Build the hybrid RAG store (dense + BM25 manifest) — see data/config.yaml `rag:`.
#   base layer (AOSP + COVESA VSS, shared):   scripts/build_index.sh /path/to/aosp
#   customer overlay:                          scripts/build_index.sh /path/to/tree <customer> [project]
# Extra flags pass through to retrieval.indexer, e.g. --scope automotive --incremental --aosp-version aosp15
set -e
ROOT="${1:-$AOSP_ROOT}"
if [ -z "$ROOT" ]; then
  echo "Usage: $0 /path/to/aosp_or_sdv_tree [customer [project]] [indexer flags...]"
  exit 1
fi
shift || true
if [ -n "$1" ] && [ "${1#--}" = "$1" ]; then
  CUSTOMER="$1"; shift
  PROJECT="default"
  if [ -n "$1" ] && [ "${1#--}" = "$1" ]; then PROJECT="$1"; shift; fi
  python -m retrieval.indexer --aosp-root "$ROOT" --customer "$CUSTOMER" --project "$PROJECT" "$@"
  echo "Store ready under indexes/stores/$CUSTOMER/$PROJECT/"
else
  python -m retrieval.indexer --aosp-root "$ROOT" --base "$@"
  echo "Store ready under indexes/stores/_base/"
fi
