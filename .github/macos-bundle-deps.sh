#!/bin/bash
# Completes a macOS app bundle after macdeployqt, then checks it.
#
# macdeployqt (Qt 5) does not follow @rpath dependencies of the non-Qt libraries it copies.
# Homebrew libraries link their siblings that way (libbrotlidec -> libbrotlicommon,
# libwebp -> libsharpyuv), so those siblings were left out and the app aborted at startup
# ("Could not load the Qt platform plugin cocoa").
#
# 1. Copies every missing @rpath library, and every library still referenced from outside
#    the bundle, from Homebrew into Contents/Frameworks (repeated until nothing is missing).
# 2. Fails if any Mach-O file in the bundle still depends on a file that is not in the bundle.
#
# Run it after macdeployqt and before codesign (install_name_tool invalidates signatures).
# Usage: .github/macos-bundle-deps.sh <path/to/app.app>

set -euo pipefail

app="${1:?usage: $0 <path/to/app.app>}"
frameworks="$app/Contents/Frameworks"
brew_lib="$(brew --prefix)/lib"

if [[ ! -d "$frameworks" ]]; then
  echo "error: $frameworks not found (run macdeployqt first)" >&2
  exit 1
fi

# Every Mach-O file in the bundle
macho_files() {
  find "$app" -type f | while IFS= read -r f; do
    if file -b "$f" | grep -q 'Mach-O'; then
      printf '%s\n' "$f"
    fi
  done
}

# Libraries a file loads (not its own install name)
dependencies() {
  otool -l "$1" | awk '
    $1 == "cmd" { want = ($2 == "LC_LOAD_DYLIB" || $2 == "LC_LOAD_WEAK_DYLIB" || $2 == "LC_REEXPORT_DYLIB"); next }
    want && $1 == "name" { print $2; want = 0 }'
}

# Prints the bundle path a dependency resolves to, or nothing when it points outside the bundle.
# @rpath is resolved against Contents/Frameworks, where macdeployqt puts every library.
resolve() {
  local file="$1" dep="$2"
  case "$dep" in
    @rpath/*) printf '%s\n' "$frameworks/${dep#@rpath/}" ;;
    @executable_path/*) printf '%s\n' "$app/Contents/MacOS/${dep#@executable_path/}" ;;
    @loader_path/*) printf '%s\n' "$(dirname "$file")/${dep#@loader_path/}" ;;
  esac
}

is_system() {
  case "$1" in
    /usr/lib/* | /System/*) return 0 ;;
    *) return 1 ;;
  esac
}

# Copies a plain library (not a framework) from Homebrew into Contents/Frameworks
copy_library() {
  local name="$1" source="$2"
  if [[ ! -f "$source" ]]; then
    echo "error: $name is needed but $source does not exist" >&2
    return 1
  fi
  echo "copying $name from $source"
  cp -L "$source" "$frameworks/$name"
  chmod 644 "$frameworks/$name"
  install_name_tool -id "@rpath/$name" "$frameworks/$name" 2>/dev/null
}

# Step 1: copy what is missing, until a pass copies nothing
for pass in 1 2 3 4 5 6 7 8 9 10; do
  copied=0
  while IFS= read -r file; do
    while IFS= read -r dep; do
      is_system "$dep" && continue
      name="${dep##*/}"
      case "$dep" in
        @rpath/*/*) continue ;; # frameworks: macdeployqt handles them, step 2 checks them
        @rpath/*)
          if [[ ! -e "$frameworks/$name" ]]; then
            copy_library "$name" "$brew_lib/$name"
            copied=1
          fi
          ;;
        @*) continue ;;
        *)
          # Absolute path outside the bundle (e.g. /opt/homebrew/...): bundle it and point to the copy
          if [[ "$dep" != *.framework/* ]]; then
            if [[ ! -e "$frameworks/$name" ]]; then
              copy_library "$name" "$dep"
            fi
            echo "relinking $name in ${file#"$app"/}"
            install_name_tool -change "$dep" "@executable_path/../Frameworks/$name" "$file" 2>/dev/null
            copied=1
          fi
          ;;
      esac
    done < <(dependencies "$file")
  done < <(macho_files)
  [[ $copied -eq 0 ]] && break
  if [[ $pass -eq 10 ]]; then
    echo "error: dependencies still changing after 10 passes" >&2
    exit 1
  fi
done

# Step 2: every dependency must be a system library or a file inside the bundle
unresolved=0
while IFS= read -r file; do
  while IFS= read -r dep; do
    is_system "$dep" && continue
    target="$(resolve "$file" "$dep")"
    if [[ -z "$target" || ! -e "$target" ]]; then
      echo "unresolved: ${file#"$app"/} -> $dep" >&2
      unresolved=1
    fi
  done < <(dependencies "$file")
done < <(macho_files)

if [[ $unresolved -ne 0 ]]; then
  echo "error: the app bundle is incomplete" >&2
  exit 1
fi
echo "bundle dependencies OK"
