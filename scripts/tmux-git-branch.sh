#!/bin/bash
MAX_LEN=25
START_LEN=7
END_LEN=15

branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)

if [ -z "$branch" ]; then
    echo ""
elif [ ${#branch} -le $MAX_LEN ]; then
    echo "$branch"
else
    echo "${branch:0:$START_LEN}...${branch: -$END_LEN}"
fi
