llama.cpp 1.0.0 on the M6, guest (poc/llama.cpp-mtlv.patch, unchanged from 5d4c8ee) vs native.
Both trees at b1b770d, the commit the v1.0.0 tag points to (they report "1.0.0-dev (build 1)"
because poc/setup-llama.sh fetches that one commit without tags or history).

tbo-summary.txt     test-backend-ops, Metal section, native and guest. 1.0.0 prints OK in color
                    even to a file; strip the escapes (sed -E 's/\x1b\[[0-9;]*m//g') before
                    matching ": OK$".
simple-*.txt        llama-simple, 64 greedy tokens, same prompt, native and guest; summary in
                    simple-summary.txt.
bench/              scripts/bench-interleaved.sh outputs; summary.txt has the means.
