#!/usr/bin/env bash
# Convert every .chd in the current folder to a .cue + .bin pair (needs chdman).
for f in *.chd; do
	chdman extractcd -i "$f" -o "${f%.chd}.cue" -ob "${f%.chd}.bin"
done
