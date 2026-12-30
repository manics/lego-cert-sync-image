#/usr/bin/bash
set -eu -o pipefail

TEST_IMAGE="${TEST_IMAGE:-test-image:latest}"

OUTPUT=$(docker run --rm "$TEST_IMAGE" whoami)
if [ "$OUTPUT" != root ]; then
  echo "Unexpected output: $OUTPUT"
  exit 1
fi

echo PASSED
