#!/bin/sh
# Two mtlv processes in one container VM: a long llama-bench, then a second one while it runs.
export LD_LIBRARY_PATH=/llama
/llama/llama-bench -m /models/Qwen3-8B-Q4_K_M.gguf -p 512 -n 256 -r 3 > /out/first.txt 2>&1 &
p=$!
sleep 12
/llama/llama-bench -m /models/Qwen3-0.6B-Q8_0.gguf -p 64 -n 16 -r 1 > /out/second.txt 2>&1
echo "second-exit=$?"
wait $p
echo "first-exit=$?"
