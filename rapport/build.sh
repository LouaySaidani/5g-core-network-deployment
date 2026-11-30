#!/usr/bin/env bash
# Genere rapport/Rapport_Reseau_5G.pdf et .docx a partir des fichiers Markdown (pandoc dans Docker + Edge)
set -euo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")"
ROOT="$(cd .. && (pwd -W 2>/dev/null || pwd))"
PARTS="rapport/partie1.md rapport/partie2.md rapport/partie3.md rapport/partie3b.md rapport/partie3c.md rapport/partie4.md"
docker run --rm -v "$ROOT:/data" -w /data pandoc/core:latest $PARTS \
  -f markdown -t html5 -s --toc --toc-depth=2 --number-sections \
  --metadata title="Réseau 5G SA conteneurisé" --metadata toc-title="Table des matières" --metadata lang=fr --css rapport/style.css --embed-resources \
  --include-before-body rapport/cover.html --resource-path=.:rapport \
  -V pagetitle="Réseau 5G SA conteneurisé" -o rapport/rapport.html
sed -i 's#<header id="title-block-header">.*</header>##' rapport.html || true
docker run --rm -v "$ROOT:/data" -w /data pandoc/core:latest $PARTS \
  -f markdown -t docx --toc --toc-depth=2 --number-sections --metadata lang=fr \
  --metadata title="Déploiement d'un réseau 5G Standalone conteneurisé" \
  --resource-path=.:rapport -o rapport/Rapport_Reseau_5G.docx
node pdf.js rapport.html Rapport_Reseau_5G.pdf
