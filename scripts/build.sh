#!/usr/bin/env bash
# Build markdown file(s) into PDF using the GerdsenAI Document Builder
# Args: <settings_path> <markdown_file|--recursive [dir]> [--output-dir <dir>] [--output-name <name>]

set -euo pipefail

# Load shared library
source "$(dirname "$0")/lib/parse-settings.sh"
detect_platform

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <settings_path> <markdown_file|--recursive [dir]> [--output-dir <dir>] [--output-name <name>]"
  exit 1
fi

SETTINGS_FILE="$1"
TARGET="$2"
shift 2

# Parse optional arguments
OUTPUT_DIR=""
OUTPUT_NAME=""
RECURSIVE_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output-dir)
      OUTPUT_DIR="${2:-}"
      OUTPUT_DIR="${OUTPUT_DIR/#\~/$HOME}"
      shift 2
      ;;
    --output-name)
      OUTPUT_NAME="${2:-}"
      shift 2
      ;;
    *)
      # For --recursive, the next arg might be the directory
      if [[ "$TARGET" == "--recursive" ]] && [[ -z "$RECURSIVE_DIR" ]]; then
        RECURSIVE_DIR="$1"
        RECURSIVE_DIR="${RECURSIVE_DIR/#\~/$HOME}"
      fi
      shift
      ;;
  esac
done

# GERDSENAI_SETTINGS_FILE wins even when a positional settings path exists.
# When the override is unset, keep the positional path if present, otherwise
# fall back to canonical / leftover `.claude/*.local.md` from older installs.
if [[ -n "${GERDSENAI_SETTINGS_FILE:-}" ]]; then
  SETTINGS_FILE="${GERDSENAI_SETTINGS_FILE/#\~/$HOME}"
else
  SETTINGS_FILE="${SETTINGS_FILE/#\~/$HOME}"
  if [[ ! -f "$SETTINGS_FILE" ]]; then
    RESOLVED="$(resolve_settings_file)"
    if [[ -f "$RESOLVED" ]]; then
      SETTINGS_FILE="$RESOLVED"
    fi
  fi
fi

# Parse settings using shared library
parse_settings "$SETTINGS_FILE"
DOC_BUILDER_PATH="$GERDSEN_DOC_BUILDER_PATH"
SETTINGS_OUTPUT_MODE="$GERDSEN_OUTPUT_MODE"
SETTINGS_OUTPUT_DIR="$GERDSEN_OUTPUT_DIR"
SETTINGS_FILENAME_PATTERN="$GERDSEN_FILENAME_PATTERN"

if [[ -z "$DOC_BUILDER_PATH" ]]; then
  echo '{"success": false, "error": "document_builder_path not found in settings"}'
  exit 1
fi

if [[ ! -d "$DOC_BUILDER_PATH" ]]; then
  echo "{\"success\": false, \"error\": \"Document Builder not found at $DOC_BUILDER_PATH\"}"
  exit 1
fi

VENV_PYTHON="$DOC_BUILDER_PATH/$VENV_PYTHON_REL"
BUILDER_SCRIPT="$DOC_BUILDER_PATH/document_builder_reportlab.py"

if [[ ! -f "$BUILDER_SCRIPT" ]]; then
  echo "{\"success\": false, \"error\": \"Builder script not found at $BUILDER_SCRIPT. Run setup to reinstall.\"}"
  exit 1
fi

if [[ ! -f "$VENV_PYTHON" ]]; then
  echo "{\"success\": false, \"error\": \"Virtual environment not found at $DOC_BUILDER_PATH/venv. Run /gerdsenai:setup to recreate it.\"}"
  exit 1
fi

# Function to build a single file and handle output
build_single_file() {
  local markdown_file="$1"
  local custom_output_dir="${2:-}"
  local custom_output_name="${3:-}"

  # Resolve to absolute path if relative
  if [[ ! "$markdown_file" = /* ]] && [[ ! "$markdown_file" =~ ^[A-Za-z]: ]]; then
    markdown_file="$(pwd)/$markdown_file"
  fi

  if [[ ! -f "$markdown_file" ]]; then
    echo "{\"success\": false, \"error\": \"File not found: $markdown_file\"}"
    return 1
  fi

  local filename
  filename=$(basename "$markdown_file")
  local source_dir
  source_dir=$(dirname "$markdown_file")

  # Pre-process: convert mermaid fenced blocks to raw HTML so codehilite
  # doesn't strip the language-mermaid class (belt-and-suspenders with the
  # same fix in document_builder_reportlab.py)
  #
  # Validate path doesn't contain characters that break inline Python
  if printf '%s' "$markdown_file" | grep -qP '[\n\r]' 2>/dev/null; then
    # Fall back to simple copy without pre-processing
    cp "$markdown_file" "$DOC_BUILDER_PATH/To_Build/$filename"
  else
    "$VENV_PYTHON" -c "
import re, sys, pathlib, shutil, html
src = pathlib.Path(sys.argv[1])
dst = pathlib.Path(sys.argv[2])
content = src.read_text(encoding='utf-8')
pattern = re.compile(r'^\x60{3}mermaid\s*\n(.*?)^\x60{3}\s*$', re.DOTALL | re.MULTILINE)
count = len(pattern.findall(content))
if count:
    def to_html(m):
        code = html.escape(m.group(1).strip())
        return '\n<pre><code class=\"language-mermaid\">' + code + '</code></pre>\n'
    content = pattern.sub(to_html, content)
    dst.write_text(content, encoding='utf-8')
    print(f'Pre-processed {count} mermaid block(s)', file=sys.stderr)
else:
    shutil.copy2(sys.argv[1], sys.argv[2])
" "$markdown_file" "$DOC_BUILDER_PATH/To_Build/$filename"
  fi

  # Set source directory env var for image path resolution
  export GERDSENAI_SOURCE_DIR="$source_dir"

  # Build the PDF
  local build_args=("$filename")
  if [[ -n "$custom_output_name" ]]; then
    build_args+=("-o" "$custom_output_name")
  fi

  local build_exit=0
  ( cd "$DOC_BUILDER_PATH" && "$VENV_PYTHON" "$BUILDER_SCRIPT" "${build_args[@]}" ) && build_exit=0 || build_exit=$?

  if [[ $build_exit -eq 0 ]]; then
    # Find the generated PDF (most recent in PDFs/)
    local pdf_path
    pdf_path=$(ls -1t "$DOC_BUILDER_PATH/PDFs/"*.pdf 2>/dev/null | head -1)

    if [[ -n "$pdf_path" ]]; then
      local final_pdf_path="$pdf_path"
      local pdf_size
      pdf_size=$(stat -c%s "$pdf_path" 2>/dev/null || stat -f%z "$pdf_path" 2>/dev/null || echo "0")

      # Determine output location
      local effective_output_dir="$custom_output_dir"
      if [[ -z "$effective_output_dir" ]]; then
        case "${SETTINGS_OUTPUT_MODE:-builder_pdfs}" in
          same_directory)
            effective_output_dir="$source_dir"
            ;;
          custom)
            effective_output_dir="${SETTINGS_OUTPUT_DIR:-}"
            ;;
          builder_pdfs|*)
            # Default: leave in PDFs/
            effective_output_dir=""
            ;;
        esac
      fi

      # Copy PDF to output location if different from builder PDFs
      if [[ -n "$effective_output_dir" ]] && [[ "$effective_output_dir" != "$DOC_BUILDER_PATH/PDFs" ]]; then
        mkdir -p "$effective_output_dir"
        local pdf_basename
        pdf_basename=$(basename "$pdf_path")
        cp "$pdf_path" "$effective_output_dir/$pdf_basename"
        final_pdf_path="$effective_output_dir/$pdf_basename"
      fi

      echo "{\"success\": true, \"pdf_path\": \"$final_pdf_path\", \"builder_pdf_path\": \"$pdf_path\", \"size_bytes\": $pdf_size}"
    else
      echo "{\"success\": true, \"warning\": \"Build succeeded but no PDF found in PDFs/\"}"
    fi
  else
    # Show recent log for diagnostics
    local log_excerpt=""
    local latest_log
    latest_log=$(ls -1t "$DOC_BUILDER_PATH/Logs/"*.log* 2>/dev/null | head -1)
    if [[ -n "${latest_log:-}" ]]; then
      log_excerpt=$(tail -10 "$latest_log" | tr '\n' '|' | sed 's/"/\\"/g')
    fi
    echo "{\"success\": false, \"error\": \"Build failed (exit code: $build_exit)\", \"log\": \"$log_excerpt\"}"
    return $build_exit
  fi
}

# Handle build modes
if [[ "$TARGET" == "--recursive" ]]; then
  # Recursive mode: find all .md files in directory tree
  SCAN_DIR="${RECURSIVE_DIR:-.}"
  SCAN_DIR="${SCAN_DIR/#\~/$HOME}"
  if [[ ! "$SCAN_DIR" = /* ]] && [[ ! "$SCAN_DIR" =~ ^[A-Za-z]: ]]; then
    SCAN_DIR="$(pwd)/$SCAN_DIR"
  fi

  echo "Scanning $SCAN_DIR for markdown files..."
  RESULTS=()
  FAIL_COUNT=0
  SUCCESS_COUNT=0

  while IFS= read -r -d '' md_file; do
    md_dir=$(dirname "$md_file")
    echo "Building: $md_file"
    if build_single_file "$md_file" "$md_dir" "$OUTPUT_NAME"; then
      ((SUCCESS_COUNT++))
    else
      ((FAIL_COUNT++))
    fi
  done < <(find "$SCAN_DIR" -name "*.md" \
    -not -path "*/node_modules/*" \
    -not -path "*/.git/*" \
    -not -path "*/venv/*" \
    -not -path "*/__pycache__/*" \
    -not -path "*/.claude/*" \
    -not -path "*/todo.md" \
    -not -name "README.md" \
    -not -name "CLAUDE.md" \
    -not -name "CHANGELOG.md" \
    -not -name "LICENSE.md" \
    -print0)

  echo "{\"recursive_complete\": true, \"success_count\": $SUCCESS_COUNT, \"fail_count\": $FAIL_COUNT}"
else
  # Single file build
  build_single_file "$TARGET" "$OUTPUT_DIR" "$OUTPUT_NAME"
fi
