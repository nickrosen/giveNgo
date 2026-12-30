#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bash Scripts/build.sh --install
open "$PWD/giveNgo.app"
printf '\nReady. Opened the updated giveNgo.app\n'
