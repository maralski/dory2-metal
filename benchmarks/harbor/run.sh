#!/bin/zsh
# Copyright 2026 Peter Marelas
# SPDX-License-Identifier: Apache-2.0
#
# Runs one benchmark through Harbor against `dory serve`, and keeps the job in benchmarks/harbor/jobs/NAME.
#
#     dory serve --think-limit 8192               in another terminal, for configurations with 10,240 tokens per answer; without the option for those with 34,816
#     benchmarks/harbor/run.sh humanevalfix       a name from configs/; further words go to `harbor run`, for example -l 5 for five tasks
#
# Needs Docker and Harbor 0.31.0 (`uv tool install harbor==0.31.0`).
set -euo pipefail
here=${0:A:h}; name=${1:?which benchmark? See $here/configs}; shift
[[ ! -e $here/jobs/$name ]] || { echo "$here/jobs/$name exists already; move it away to run the benchmark again" >&2; exit 1 }
curl -fsS http://127.0.0.1:8427/v1/models > /dev/null || { echo "start \`dory serve\` first" >&2; exit 1 }
cd $here
PYTHONPATH=$here caffeinate -i harbor run --config configs/$name.yaml --jobs-dir jobs --job-name $name --yes "$@"
