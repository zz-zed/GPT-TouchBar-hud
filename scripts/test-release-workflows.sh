#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1
"${RELEASE_TEST_PYTHON:-python3}" Tests/ReleasePublishTests.py
if [[ "${1:-}" == --public-text-already-checked ]]; then
    shift
else
    "${RELEASE_TEST_PYTHON:-python3}" Tests/PublicTextPublishTests.py
fi
"${RELEASE_TEST_PYTHON:-python3}" Tests/ReleaseGitHubAdapterTests.py
"${RELEASE_TEST_PYTHON:-python3}" Tests/BuildPackageTests.py
"${RELEASE_TEST_PYTHON:-python3}" Tests/CoreLibraryReuseTests.py
"${RELEASE_TEST_PYTHON:-python3}" Tests/PublicReleaseVerificationTests.py
"${RELEASE_TEST_PYTHON:-python3}" Tests/HistoricalSourceFixtureTests.py
exec "${RELEASE_TEST_PYTHON:-python3}" Tests/UpdateCompatibilityContractTests.py "$@"
