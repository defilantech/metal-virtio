#!/bin/bash
# Checks that the apple/container fork's copies of the device and executor code are this repo's, file for
# file. The only accepted differences are the fork's own adaptations, recorded in scripts/vendored/*.diff
# (an include path, an availability attribute, and the log sink). Exits 0 when everything matches.
#   scripts/check-vendored.sh <container fork checkout>
set -uo pipefail
fork=${1:?container fork checkout}
cd "$(dirname "$0")/.." || exit
pairs="
Sources/ContainerMetalGPU/ExecutorProcess.swift host/Sources/mvgpu-host/ExecutorProcess.swift
Sources/ContainerMetalGPU/MetalExecutor.swift host/Sources/mvgpu-host/MetalExecutor.swift
Sources/ContainerMetalGPU/VirtioGPU.swift host/Sources/mvgpu-host/VirtioGPU.swift
Sources/ContainerMetalGPU/Protocol.swift host/Sources/mvgpu-host/Protocol.swift
Sources/ContainerMetalGPU/Limits.swift host/Sources/mvgpu-host/Limits.swift
Sources/ExecIPC/ExecIPC.c host/Sources/ExecIPC/ExecIPC.c
Sources/ExecIPC/include/ExecIPC.h host/Sources/ExecIPC/include/ExecIPC.h
Sources/MsgExec/MsgExec.m host/Sources/MsgExec/MsgExec.m
Sources/MsgExec/include/MsgExec.h host/Sources/MsgExec/include/MsgExec.h
Sources/MsgExec/mtlcpp_allowlist.inc host/Sources/MsgExec/mtlcpp_allowlist.inc
Sources/MsgExec/mtlcpp_arrays.inc poc/mtlcpp/runtime/mtlcpp_arrays.inc
Sources/MsgExec/mtlcpp_wire.h poc/mtlcpp/runtime/mtlcpp_wire.h
Sources/MtlvExec/MtlvExec.m host/Sources/MtlvExec/MtlvExec.m
Sources/MtlvExec/include/MtlvExec.h host/Sources/MtlvExec/include/MtlvExec.h
Sources/mvgpu-exec/main.m host/Sources/mvgpu-exec/main.m
"
bad=0
while read -r theirs ours; do
    [ -n "$theirs" ] || continue
    if [ ! -f "$fork/$theirs" ]; then echo "MISSING $theirs"; bad=1; continue; fi
    expected=scripts/vendored/$(basename "$theirs").diff
    got=$(diff "$ours" "$fork/$theirs")
    want=$([ -f "$expected" ] && cat "$expected")
    if [ "$got" != "$want" ]; then
        echo "DIFFERS $theirs (vs $ours):"
        diff <(echo "$want") <(echo "$got") | head -12
        bad=1
    fi
done <<< "$pairs"
[ $bad = 0 ] && echo "vendored files match" || echo "vendored files DO NOT match"
exit $bad
