#!/usr/bin/env bash
# Automates Pilgrim Journal TestFlight archive, verification, and upload (iOS + macOS).
# Follows docs/development.md ("릴리스 아카이브") without external dependencies (no Ruby/fastlane).
#
# Auth modes:
#   1. App Store Connect API Key (recommended for headless CLI):
#      Set ASC_KEY_ID, ASC_ISSUER_ID, and optional ASC_KEY_PATH
#      (defaults to ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8),
#      or place them in ~/.config/pilgrim-release/env (chmod 600).
#   2. Xcode Account fallback:
#      If ASC_KEY_ID / ASC_ISSUER_ID are unset, uses Xcode's signed-in Apple account.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PROJECT="$ROOT/PilgrimJournal/PilgrimJournal.xcodeproj"
PBXPROJ="$PROJECT/project.pbxproj"
EXPORT_PLIST="$ROOT/PilgrimJournal/AppStoreExportOptions.plist"
SCHEME="PilgrimJournalApp"
ENV_FILE="${PILGRIM_RELEASE_ENV:-$HOME/.config/pilgrim-release/env}"

PLATFORM_ARG="all"
BUMP_MODE="none"
TARGET_BUILD=""
TARGET_VERSION=""
SKIP_CHECK=0
DRY_RUN=0

usage() {
    cat <<'EOF'
사용법:
  ./scripts/release-testflight.sh [옵션]

옵션:
  --version <X.Y.Z>       MARKETING_VERSION을 X.Y.Z로 지정 (Debug/Release 모두)
  --bump                  CURRENT_PROJECT_VERSION을 +1 올림 (Debug/Release 모두)
  --build <N>             CURRENT_PROJECT_VERSION을 N으로 지정 (Debug/Release 모두)
  --platform <p>          iOS | macOS | all (기본값: all)
  --skip-check            ./scripts/check.sh 생략
  --dry-run               아카이브 + 버전 검증 + .release/ 복사까지만 수행 (업로드 안 함)
  -h, --help              도움말 출력

인증 (선택 — App Store Connect API 키):
  ~/.config/pilgrim-release/env (chmod 600) 또는 환경변수에 설정:
    ASC_KEY_ID=<Key ID>
    ASC_ISSUER_ID=<Issuer UUID>
    ASC_KEY_PATH=$HOME/.appstoreconnect/private_keys/AuthKey_<Key ID>.p8
  미설정 시 Xcode → Settings → Accounts에 로그인된 Apple 계정을 사용합니다.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || { echo "--version 값이 필요합니다." >&2; exit 1; }
            TARGET_VERSION="$2"
            shift 2
            ;;
        --bump)
            BUMP_MODE="increment"
            shift
            ;;
        --build)
            [[ $# -ge 2 ]] || { echo "--build 값이 필요합니다." >&2; exit 1; }
            BUMP_MODE="set"
            TARGET_BUILD="$2"
            shift 2
            ;;
        --platform)
            [[ $# -ge 2 ]] || { echo "--platform 값이 필요합니다." >&2; exit 1; }
            PLATFORM_ARG="$2"
            shift 2
            ;;
        --skip-check)
            SKIP_CHECK=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "알 수 없는 옵션: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

case "$PLATFORM_ARG" in
    all) PLATFORMS=(iOS macOS) ;;
    iOS|macOS) PLATFORMS=("$PLATFORM_ARG") ;;
    *)
        echo "--platform은 iOS, macOS, all 중 하나여야 합니다: $PLATFORM_ARG" >&2
        exit 1
        ;;
esac

if [[ -f "$ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$ENV_FILE"
fi

current_build() {
    grep -m1 'CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | sed -E 's/.*CURRENT_PROJECT_VERSION = ([0-9]+);.*/\1/'
}

CURRENT=$(current_build)
if [[ -z "$CURRENT" ]]; then
    echo "project.pbxproj에서 CURRENT_PROJECT_VERSION을 읽을 수 없습니다." >&2
    exit 1
fi

if [[ "$BUMP_MODE" == "increment" ]]; then
    TARGET_BUILD=$((CURRENT + 1))
elif [[ "$BUMP_MODE" == "none" ]]; then
    TARGET_BUILD="$CURRENT"
fi

if ! [[ "$TARGET_BUILD" =~ ^[0-9]+$ ]]; then
    echo "빌드 번호는 양의 정수여야 합니다: $TARGET_BUILD" >&2
    exit 1
fi

if [[ -n "$TARGET_VERSION" ]]; then
    echo "마케팅 버전 변경: → $TARGET_VERSION"
    python3 -c '
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
target = sys.argv[2]
text = path.read_text(encoding="utf-8")
updated, count = re.subn(r"(MARKETING_VERSION = )[0-9.]+;", rf"\g<1>{target};", text)
assert count >= 2, f"Expected >=2 MARKETING_VERSION entries, got {count}"
path.write_text(updated, encoding="utf-8")
print(f"MARKETING_VERSION 업데이트 완료 ({count}곳)")
' "$PBXPROJ" "$TARGET_VERSION"
fi

if [[ "$TARGET_BUILD" != "$CURRENT" ]]; then
    echo "빌드 번호 변경: $CURRENT → $TARGET_BUILD"
    python3 -c '
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
target = sys.argv[2]
text = path.read_text(encoding="utf-8")
updated, count = re.subn(r"(CURRENT_PROJECT_VERSION = )[0-9]+;", rf"\g<1>{target};", text)
assert count >= 2, f"Expected >=2 CURRENT_PROJECT_VERSION entries, got {count}"
path.write_text(updated, encoding="utf-8")
print(f"project.pbxproj 업데이트 완료 ({count}곳)")
' "$PBXPROJ" "$TARGET_BUILD"
fi

echo "=== Pilgrim Journal TestFlight Release (build $TARGET_BUILD, platforms: ${PLATFORMS[*]}) ==="

if [[ "$SKIP_CHECK" -eq 0 ]]; then
    echo "-> ./scripts/check.sh 실행"
    (cd "$ROOT" && ./scripts/check.sh)
fi

# Build outside iCloud-synced directories so fileprovider extended attributes never break codesign.
BUILD_ROOT=$(mktemp -d /tmp/pilgrim-release.XXXXXX)
trap 'rm -rf "$BUILD_ROOT"' EXIT

RELEASE_ARCHIVE_DIR="$ROOT/.release/build$TARGET_BUILD"
mkdir -p "$RELEASE_ARCHIVE_DIR"

AUTH_ARGS=()
if [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" ]]; then
    KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
    if [[ ! -f "$KEY_PATH" ]]; then
        echo "App Store Connect API 키 파일이 없습니다: $KEY_PATH" >&2
        exit 1
    fi
    echo "-> 인증 방식: App Store Connect API Key ($ASC_KEY_ID)"
    AUTH_ARGS=(
        -authenticationKeyPath "$KEY_PATH"
        -authenticationKeyID "$ASC_KEY_ID"
        -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    )
else
    echo "-> 인증 방식: Xcode 계정 (API 키 미설정)"
fi

for platform in "${PLATFORMS[@]}"; do
    ARCHIVE_PATH="$BUILD_ROOT/PilgrimJournal-$platform.xcarchive"
    DD_PATH="$BUILD_ROOT/DerivedData-$platform"

    echo "-> [$platform] 아카이브 생성 중..."
    xcodebuild \
        -project "$PROJECT" \
        -scheme "$SCHEME" \
        -configuration Release \
        -destination "generic/platform=$platform" \
        -archivePath "$ARCHIVE_PATH" \
        -derivedDataPath "$DD_PATH" \
        -allowProvisioningUpdates \
        ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} \
        archive

    ACTUAL_BUILD=$(/usr/libexec/PlistBuddy -c "Print :ApplicationProperties:CFBundleVersion" "$ARCHIVE_PATH/Info.plist")
    if [[ "$ACTUAL_BUILD" != "$TARGET_BUILD" ]]; then
        echo "[$platform] CFBundleVersion 불일치: expected=$TARGET_BUILD actual=$ACTUAL_BUILD" >&2
        exit 1
    fi
    echo "-> [$platform] CFBundleVersion=$ACTUAL_BUILD 확인 완료"

    rm -rf "$RELEASE_ARCHIVE_DIR/PilgrimJournal-$platform.xcarchive"
    cp -R "$ARCHIVE_PATH" "$RELEASE_ARCHIVE_DIR/PilgrimJournal-$platform.xcarchive"
    echo "-> [$platform] 아카이브 보관: $RELEASE_ARCHIVE_DIR/PilgrimJournal-$platform.xcarchive"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "-> [$platform] --dry-run이므로 업로드를 건너뜁니다."
        continue
    fi

    echo "-> [$platform] TestFlight 업로드 중..."
    xcodebuild -exportArchive \
        -archivePath "$ARCHIVE_PATH" \
        -exportOptionsPlist "$EXPORT_PLIST" \
        -exportPath "$BUILD_ROOT/export-$platform" \
        -allowProvisioningUpdates \
        ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"}
    echo "-> [$platform] 업로드 완료!"
done

echo "=== 완료 (build $TARGET_BUILD) ==="
if [[ -n "$TARGET_VERSION" ]]; then
    echo "마케팅 버전 변경: → $TARGET_VERSION"
    python3 -c '
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
target = sys.argv[2]
text = path.read_text(encoding="utf-8")
updated, count = re.subn(r"(MARKETING_VERSION = )[0-9.]+;", rf"\g<1>{target};", text)
assert count >= 2, f"Expected >=2 MARKETING_VERSION entries, got {count}"
path.write_text(updated, encoding="utf-8")
print(f"MARKETING_VERSION 업데이트 완료 ({count}곳)")
' "$PBXPROJ" "$TARGET_VERSION"
fi

if [[ "$TARGET_BUILD" != "$CURRENT" ]]; then
    echo "참고: 빌드 번호 변경을 커밋하세요 → git commit -am \"build: bump TestFlight build to $TARGET_BUILD\""
fi
