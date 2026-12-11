#!/bin/bash
set -euo pipefail
project=$(cd "$(dirname "$0")/.." && pwd -P)
pandoc --standalone --metadata title='从一条消息理解哆啦中枢' --metadata lang=zh-CN \
    --css=guide.css --toc --toc-depth=3 --template="$project/Docs/guide-template.html" \
    "$project/Docs/ELI5.md" -o "$project/Docs/ELI5.html"
