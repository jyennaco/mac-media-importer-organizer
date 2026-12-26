#!/bin/bash
#
# mega_sync_albums.sh
#
# One-way sync of the curated family albums between a local drive and the Mega Cloud Drive using
# MEGAcmd. By default:
#
#   /Volumes/BACKUP21/yennaco-family-media/Albums      <-> /yennaco-family-media/Albums
#   /Volumes/BACKUP21/yennaco-family-media/VideoAlbums <-> /yennaco-family-media/VideoAlbums
#
# --upload (default): uploads files that are missing on Mega or whose size differs. Files on Mega
# that are not local are left alone, logged as warnings and summarized at the end.
#
# --download: downloads files on Mega that have no local file at the same path. It never
# overwrites a local file, so a file whose size differs is left as it is locally.
#
# Neither mode deletes, moves or renames existing files, locally or on Mega. A file that was
# renamed or moved on one side is therefore copied again, and the old copy stays on the other.
#
# This does not use [mega-sync], which is two-way: a deletion on Mega would delete the original.
#
# Not transferred: hidden files, Thumbs.db, Icon files and DRAFT_ folders.
#
# Usage:
#     ./mega_sync_albums.sh [--upload|--download] [--local-root PATH] [--mega-root PATH]
#                           [--albums NAME[,NAME...]] [-n|--dry-run] [-y|--yes]
#
# Args (OPTIONAL):
#     --upload          Copy from the local root to Mega (default)
#     --download        Copy from Mega to the local root
#     --local-root PATH Local directory holding the albums
#     --mega-root PATH  Mega directory holding the albums
#     --albums LIST     Comma-separated directories under both roots (default: Albums,VideoAlbums)
#     -n, --dry-run     List what would be transferred, then exit
#     -y, --yes         Transfer without asking for confirmation
#     -h, --help        Show the usage
#
# Prerequisites: MEGAcmd installed and logged in. Do not run while mantis is uploading, since
# mantis kills the MEGAcmd server when it retries.
#

localRoot="/Volumes/BACKUP21/yennaco-family-media"
megaRoot="/yennaco-family-media"
albums="Albums,VideoAlbums"

mode=""
dryRun=0
assumeYes=0

function logInfo() { echo "$(date "+%F %T") [INFO]: ${1}"; }
function logWarn() { echo "$(date "+%F %T") [WARN]: ${1}"; }
function logErr() { echo "$(date "+%F %T") [ERROR]: ${1}" >&2; }

function usage() {
    echo "Usage: ${0} [--upload|--download] [--local-root PATH] [--mega-root PATH]"
    echo "       [--albums NAME[,NAME...]] [-n|--dry-run] [-y|--yes] [-h|--help]"
}

function setMode() {
    if [ -n "${mode}" ] && [ "${mode}" != "${1}" ]; then logErr "Use only one of --upload or --download"; exit 1; fi
    mode="${1}"
}

while [ $# -gt 0 ]; do
    case "${1}" in
        --upload) setMode upload ;;
        --download) setMode download ;;
        --local-root|--mega-root|--albums)
            if [ -z "${2}" ] || [[ "${2}" == -* ]]; then logErr "Missing value for: ${1}"; usage >&2; exit 1; fi
            case "${1}" in
                --local-root) localRoot="${2}" ;;
                --mega-root) megaRoot="${2}" ;;
                --albums) albums="${2}" ;;
            esac
            shift ;;
        -n|--dry-run) dryRun=1 ;;
        -y|--yes) assumeYes=1 ;;
        -h|--help) usage; exit 0 ;;
        *) logErr "Unknown argument: ${1}"; usage >&2; exit 1 ;;
    esac
    shift
done
mode="${mode:-upload}"

localRoot="${localRoot%/}"
megaRoot="${megaRoot%/}"
if [[ "${megaRoot}" != /?* ]]; then logErr "The Mega root must be a directory path starting with /"; exit 1; fi

# Split the albums on commas, trimming surrounding spaces and slashes
albumDirs=()
IFS=',' read -r -a albumArgs <<< "${albums}"
for albumDir in "${albumArgs[@]}"; do
    albumDir=$(echo "${albumDir}" | sed -e 's|^[[:space:]]*||' -e 's|[[:space:]]*$||' -e 's|/*$||')
    if [ -z "${albumDir}" ]; then continue; fi
    if [[ "/${albumDir}/" == *"/../"* || "${albumDir}" == /* ]]; then logErr "Invalid album: ${albumDir}"; exit 1; fi
    albumDirs+=("${albumDir}")
done
if [ ${#albumDirs[@]} -eq 0 ]; then logErr "No albums provided"; exit 1; fi

export PATH="${PATH}:/Applications/MEGAcmd.app/Contents/MacOS"
for cmd in mega-whoami mega-ls mega-mkdir mega-put mega-get; do
    if ! command -v ${cmd} > /dev/null; then logErr "Command not found: ${cmd}, install MEGAcmd"; exit 1; fi
done
if ! mega-whoami > /dev/null 2>&1; then logErr "Not logged in to Mega, run: mega-login"; exit 1; fi

if [ ! -d "${localRoot}" ]; then
    logErr "Local root not found (is the drive mounted?): ${localRoot}"
    exit 1
fi
if [ "${mode}" == "upload" ]; then
    for albumDir in "${albumDirs[@]}"; do
        if [ ! -d "${localRoot}/${albumDir}" ]; then logErr "Directory not found: ${localRoot}/${albumDir}"; exit 1; fi
    done
fi

workDir=$(mktemp -d) || exit 1
partDir=""    # Holds the file being downloaded
trap 'rm -rf "${workDir}" ${partDir:+"${partDir}"}' EXIT
uploadList="${workDir}/upload.txt"    # <size><TAB><path relative to the roots>
megaOnlyList="${workDir}/mega_only.txt"    # <size><TAB><path relative to the roots>
touch "${uploadList}" "${megaOnlyList}"

# macOS may return decomposed accented characters, so compare names in composed form
function normalize() { iconv -f UTF-8-MAC -t UTF-8; }

for albumDir in "${albumDirs[@]}"; do
    logInfo "Comparing: ${albumDir}"

    # Local files as: <size><TAB><relative path>. An album may not exist yet when downloading.
    : > "${workDir}/local.txt"
    : > "${workDir}/local_all.txt"
    if [ -d "${localRoot}/${albumDir}" ]; then
        ( cd "${localRoot}" && find "${albumDir}" \( -name 'DRAFT_*' -o -name '.*' \) -prune -o \
            -type f ! -name 'Thumbs.db' ! -name $'Icon\r' -exec stat -f '%z%t%N' {} + ) > "${workDir}/local.txt"
        if [ $? -ne 0 ]; then logErr "Problem listing: ${localRoot}/${albumDir}"; exit 1; fi
        ( cd "${localRoot}" && find "${albumDir}" -type f ) > "${workDir}/local_all.txt"
        if [ $? -ne 0 ]; then logErr "Problem listing: ${localRoot}/${albumDir}"; exit 1; fi
    fi
    normalize < "${workDir}/local.txt" > "${workDir}/local_normalized.txt" || exit 1

    # Remote files in the same format. A failed listing must not look like an empty folder.
    mega-ls -lr "${megaRoot}/${albumDir}" > "${workDir}/ls.txt"
    res=$?
    if [ ${res} -eq 53 ] && [ "${mode}" == "upload" ]; then
        logInfo "Not on Mega yet: ${megaRoot}/${albumDir}"    # 53 is MEGAcmd's "not found"
        : > "${workDir}/ls.txt"
    elif [ ${res} -ne 0 ]; then
        logErr "Problem listing on Mega: ${megaRoot}/${albumDir}"
        exit 1
    fi
    awk -v root="${megaRoot#/}/" '
        /^[-dr][^ ]* +[0-9-]+ +[0-9-]+ +[0-9][0-9][A-Za-z]+[0-9]+ [0-9:]+ / {
            if (substr($0, 1, 1) != "-") next
            size = $3
            name = $0
            sub(/^[^ ]+ +[0-9-]+ +[0-9]+ +[^ ]+ [^ ]+ /, "", name)
            print size "\t" dir "/" name
            next
        }
        /: *$/ {
            dir = $0
            sub(/: *$/, "", dir)
            sub(/^\//, "", dir)
            if (index(dir, root) == 1) dir = substr(dir, length(root) + 1)
        }
    ' "${workDir}/ls.txt" | normalize > "${workDir}/remote.txt"

    # Files on Mega with no local file at that path. Skipped local files count as present here.
    normalize < "${workDir}/local_all.txt" > "${workDir}/local_all_normalized.txt" || exit 1
    awk -v local="${workDir}/local_all_normalized.txt" '
        BEGIN { while ((getline line < local) > 0) onDisk[line] = 1 }
        { path = $0; sub(/^[^\t]*\t/, "", path); if (!(path in onDisk)) print }
    ' "${workDir}/remote.txt" > "${workDir}/mega_only_dir.txt"
    if [ "${mode}" == "upload" ]; then
        while IFS=$'\t' read -r size relPath; do
            logWarn "On Mega but not local: ${relPath}"
        done < "${workDir}/mega_only_dir.txt"
    fi
    cat "${workDir}/mega_only_dir.txt" >> "${megaOnlyList}"

    # Keep the local (original) spelling of each file that has no size and name match on Mega
    awk -v remote="${workDir}/remote.txt" -v normalized="${workDir}/local_normalized.txt" '
        BEGIN { while ((getline line < remote) > 0) onMega[line] = 1 }
        { getline key < normalized; if (!(key in onMega)) print }
    ' "${workDir}/local.txt" >> "${uploadList}"
done

# Count and total size of the files in a <size><TAB><path> list
function sizeGb() { awk -F '\t' '{ bytes += $1 } END { printf "%.2f GB", bytes / 1024 / 1024 / 1024 }' "${1}"; }

function confirmTransfer() {
    if [ ${assumeYes} -eq 1 ]; then return; fi
    read -p "Proceed with the ${mode}? [y/n]: " confirm
    if [[ "${confirm}" != "y" ]]; then logInfo "Cancelled the ${mode}"; exit 0; fi
}

###############################################################################
# DOWNLOAD
###############################################################################

if [ "${mode}" == "download" ]; then
    downloadList="${workDir}/download.txt"
    # The same files are skipped in both directions
    awk '{ path = $0; sub(/^[^\t]*\t/, "", path) }
        ("/" path) !~ /\/(\.|DRAFT_[^\/]*\/|Thumbs\.db$|Icon\r$)/' "${megaOnlyList}" > "${downloadList}"

    total=$(wc -l < "${downloadList}" | tr -d ' ')
    if [ "${total}" -eq 0 ]; then logInfo "Nothing to download from: ${megaRoot}"; exit 0; fi
    totalSize=$(sizeGb "${downloadList}")

    if [ ${dryRun} -eq 1 ]; then
        cut -f 2- "${downloadList}"
        logInfo "Dry run: ${total} files (${totalSize}) would be downloaded to: ${localRoot}"
        exit 0
    fi

    logInfo "${total} files (${totalSize}) to download to: ${localRoot}"
    confirmTransfer

    count=0
    downloaded=0
    skipped=0
    failed=0
    while IFS=$'\t' read -r -u 3 size relPath; do
        count=$((count + 1))
        localPath="${localRoot}/${relPath}"
        # Never recreate the root, such as after the drive is unplugged
        if [ ! -d "${localRoot}" ]; then logErr "Local root is gone: ${localRoot}"; exit 2; fi
        # Also catches names that differ only in case on a case-insensitive drive
        if [ -e "${localPath}" ]; then
            logWarn "Not overwriting an existing local file: ${relPath}"
            skipped=$((skipped + 1))
            continue
        fi
        logInfo "Downloading ${count} of ${total}: ${relPath}"

        # Download into a hidden directory first, so a partial file never takes the real name
        localDir=$(dirname "${localPath}")
        if mkdir -p "${localDir}" && partDir=$(mktemp -d "${localDir}/.mega_download.XXXXXX") \
            && mega-get "${megaRoot}/${relPath}" "${partDir}/" \
            && [ "$(stat -f '%z' "${partDir}/$(basename "${relPath}")")" == "${size}" ] \
            && mv -n "${partDir}/$(basename "${relPath}")" "${localPath}"; then
            downloaded=$((downloaded + 1))
        else
            logErr "Problem downloading: ${relPath}"
            failed=$((failed + 1))
        fi
        if [ -n "${partDir}" ]; then rm -rf "${partDir}"; partDir=""; fi
    done 3< "${downloadList}"

    logInfo "Downloaded ${downloaded} of ${total} files, skipped ${skipped}, failed ${failed}"
    if [ ${failed} -ne 0 ]; then logErr "Run this script again to retry the failed downloads"; exit 2; fi
    exit 0
fi

###############################################################################
# UPLOAD
###############################################################################

# Printed on exit, so the summary comes last however the script ends from here on
function printMegaOnlySummary() {
    megaOnly=$(wc -l < "${megaOnlyList}" | tr -d ' ')
    if [ "${megaOnly}" -eq 0 ]; then logInfo "Summary: no files on Mega are missing locally"; return; fi
    logWarn "Summary: ${megaOnly} files ($(sizeGb "${megaOnlyList}")) are on Mega but not local, by folder:"
    cut -f 2- "${megaOnlyList}" | awk -F / '{ sub("/[^/]*$", ""); count[$0]++ }
        END { for (dir in count) printf "%7d  %s\n", count[dir], dir }' | sort -k 2
}
trap 'printMegaOnlySummary; rm -rf "${workDir}"' EXIT

total=$(wc -l < "${uploadList}" | tr -d ' ')
if [ "${total}" -eq 0 ]; then logInfo "Mega is up to date, nothing to upload"; exit 0; fi
totalSize=$(sizeGb "${uploadList}")

if [ ${dryRun} -eq 1 ]; then
    cut -f 2- "${uploadList}"
    logInfo "Dry run: ${total} files (${totalSize}) would be uploaded to Mega under: ${megaRoot}"
    exit 0
fi

logInfo "${total} files (${totalSize}) to upload to Mega under: ${megaRoot}"
confirmTransfer

count=0
failed=0
lastDir=""
# Read the list on fd 3 so that the mega commands cannot consume it from stdin
while IFS=$'\t' read -r -u 3 size relPath; do
    count=$((count + 1))
    remoteDir="${megaRoot}/$(dirname "${relPath}")"
    logInfo "Uploading ${count} of ${total}: ${relPath}"
    if [ "${remoteDir}" != "${lastDir}" ]; then
        mega-mkdir -p "${remoteDir}" > /dev/null 2>&1    # Fails harmlessly if it already exists
        lastDir="${remoteDir}"
    fi
    if ! mega-put "${localRoot}/${relPath}" "${remoteDir}/"; then
        logErr "Problem uploading: ${relPath}"
        failed=$((failed + 1))
    fi
done 3< "${uploadList}"

if [ ${failed} -ne 0 ]; then
    logErr "${failed} of ${total} uploads failed, run this script again to retry them"
    exit 2
fi
logInfo "Uploaded ${total} files to Mega"
exit 0
