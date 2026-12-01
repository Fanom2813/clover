#!/bin/sh
# Cuts the Geist faces down to what Clover draws with them.
#   sh tools/subset_fonts.sh <path to vercel/geist-font>/fonts
# Needs fonttools (pip install fonttools). Characters outside a subset are
# drawn with the system's fonts.
set -e
G="$1"
OUT="$(dirname "$0")/../assets/fonts"
# Latin, Greek, Cyrillic, punctuation, arrows, maths, box drawing.
TEXT='U+0020-007E,U+00A0-024F,U+0370-03FF,U+0400-045F,U+2000-206F,U+20AC,U+2122,U+2190-21FF,U+2200-22FF,U+2318,U+2325,U+2303,U+23CE,U+2500-257F,U+25A0-25FF,U+2713-2718,U+FFFD'
# Headings: Latin and punctuation.
HEAD='U+0020-007E,U+00A0-017F,U+2010-2027,U+20AC,U+2122,U+FFFD'
# The pixel face draws only Clover's own few words.
MARK='U+0020-007E,U+00B7'

cut_face() {
    python3 -m fontTools.subset "$G/$1.ttf" --unicodes="$2" --layout-features='kern,liga,calt,tnum' \
        --no-hinting --desubroutinize --name-IDs='0,1,2,3,4,5,6,13,14,16,17' --drop-tables+=meta \
        --output-file="$OUT/$(basename "$1").ttf"
}

cut_face Geist/ttf/Geist-Regular "$TEXT"
cut_face Geist/ttf/Geist-Medium "$TEXT"
cut_face Geist/ttf/Geist-SemiBold "$TEXT"
cut_face GeistMono/ttf/GeistMono-Regular "$TEXT"
cut_face GeistMono/ttf/GeistMono-Medium "$HEAD"
cut_face GeistSerif/ttf/GeistSerif-Regular "$HEAD"
cut_face GeistPixel/ttf/GeistPixel-Square "$MARK"
