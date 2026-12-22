#!/bin/zsh -f
set -euo pipefail
cd "${0:A:h:h}"
/bin/zsh tests/auth/run.sh
/bin/zsh tests/review/run.sh
