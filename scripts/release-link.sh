#!/bin/bash
# CodeEditLanguages ships a static archive with debug maps pointing to the vendor's
# build machine. Strip only that archive's debug records, retaining our own dSYMs.
set -euo pipefail
args=("$@")
products=""
output=""
for ((i=0; i<$#; i++)); do
    case "${args[i]}" in
        -F*/Build/Products/Release) products="${args[i]#-F}" ;;
        -o) output="${args[i+1]}" ;;
    esac
done
if [[ -n "$products" && -n "$output" ]]; then
    for ((i=0; i+1<$#; i++)); do
        if [[ "${args[i]}" == -framework && "${args[i+1]}" == CodeLanguages_Container ]]; then
            source="$products/CodeLanguages_Container.framework/CodeLanguages_Container"
            # A single-architecture link writes directly into Contents/MacOS. Keep the
            # archive outside the bundle and available to dsymutil after linking.
            intermediates="$products/../../Intermediates.noindex/StudioLanguages"
            mkdir -p "$intermediates"
            archive="$intermediates/$(basename "$output").languages.a"
            xcrun strip -S -o "$archive" "$source"
            args[i]="$archive"
            unset 'args[i+1]'
            break
        fi
    done
fi
exec xcrun clang "${args[@]}"
