#!/bin/bash
#
# Restic Backup and Restore Script
# Supports multiple paths and multiple hosts with automatic organization
#
# NOTE: This script will automatically escalate to root privileges to ensure
#       all files can be read during backup operations.
#
# IMPORTANT: Set these environment variables before running:
#   export B2_ACCOUNT_ID="your_account_id"
#   export B2_ACCOUNT_KEY="your_account_key"
#   export RESTIC_REPOSITORY="b2:your-bucket:backups/\$(hostname)"
#   export RESTIC_PASSWORD="your_restic_password"
#   export BACKUP_PATHS="/path1 /path2 /path3"
#
# Or create a config file at ~/.config/restic/env with:
#   B2_ACCOUNT_ID=your_account_id
#   B2_ACCOUNT_KEY=your_account_key
#
#   # Repository path - can include hostname for per-host organization
#   # Note: Use single quotes or escape $ to delay evaluation
#   RESTIC_REPOSITORY="b2:your-bucket:backups/$(hostname)"
#
#   RESTIC_PASSWORD=your_restic_password
#
#   # Multiple backup paths (space-separated)
#   BACKUP_PATHS="/home/user /etc /var/www"
#
#   # Optional: Global tags applied to ALL backups (space-separated)
#   BACKUP_TAGS="production server"
#
#   # Optional: Per-path tags (format: "path:tag1,tag2,tag3")
#   # Creates separate backups for each path with specific tags
#   BACKUP_PATH_TAGS=(
#       "/home:personal,documents"
#       "/etc:system,config"
#       "/var/www:webserver,nginx"
#   )
#
#   # Optional: Hostname override (defaults to system hostname)
#   BACKUP_HOSTNAME="$(hostname)"
#
# Note: If BACKUP_PATH_TAGS is set, it takes precedence over BACKUP_PATHS.
#       Each path in BACKUP_PATH_TAGS gets backed up separately with its tags.
#       If BACKUP_PATHS is used, all paths are backed up together.
#
# Then run: chmod 600 ~/.config/restic/env

set -euo pipefail  # Exit on error, undefined vars, pipe failures

# Escalate to root if not already running as root
if [[ $EUID -ne 0 ]]; then
    echo "Escalating to root privileges for full file access..."

    # Preserve the original user's home directory and config path
    export SUDO_USER_HOME="$HOME"
    export RESTIC_CONFIG="${RESTIC_CONFIG:-$HOME/.config/restic/env}"

    # Get absolute path to this script to prevent relative path issues
    SCRIPT_PATH="$(realpath "$0")"

    # Re-execute this script with sudo, preserving environment
    exec sudo -E HOME="$HOME" "$SCRIPT_PATH" "$@"
fi

# Configuration
# Use the preserved home directory if running via sudo
if [[ -n "${SUDO_USER_HOME:-}" ]]; then
    USER_HOME="$SUDO_USER_HOME"
else
    USER_HOME="$HOME"
fi

BACKUP_PATHS="${BACKUP_PATHS:-/mnt/d/backup}"
BACKUP_HOSTNAME="${BACKUP_HOSTNAME:-$(hostname)}"
BACKUP_TAGS="${BACKUP_TAGS:-}"
LOG_DIR="${LOG_DIR:-$USER_HOME/.config/restic/logs}"
LOG_FILE="$LOG_DIR/restic_$(date +%Y-%m-%d).log"
CONFIG_FILE="${RESTIC_CONFIG:-$USER_HOME/.config/restic/env}"

# Initialize BACKUP_PATH_TAGS as empty array if not set
declare -a BACKUP_PATH_TAGS

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# ===== FUNCTION DEFINITIONS (must come before they're called) =====

# Logging functions
log() {
    local msg="${GREEN}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $*"
    echo -e "$msg"
    # Only write to log file if it exists and is writable
    [[ -w "$LOG_FILE" ]] 2>/dev/null && echo -e "$msg" >> "$LOG_FILE"
}

error() {
    local msg="${RED}[ERROR]${NC} $*"
    echo -e "$msg" >&2
    # Only write to log file if it exists and is writable
    [[ -w "$LOG_FILE" ]] 2>/dev/null && echo -e "$msg" >> "$LOG_FILE"
}

warn() {
    local msg="${YELLOW}[WARN]${NC} $*"
    echo -e "$msg"
    # Only write to log file if it exists and is writable
    [[ -w "$LOG_FILE" ]] 2>/dev/null && echo -e "$msg" >> "$LOG_FILE"
}

# Security validation functions
validate_snapshot_id() {
    local snapshot="$1"
    # Allow 'latest' or hexadecimal snapshot IDs (8-64 chars)
    if [[ "$snapshot" == "latest" ]] || [[ "$snapshot" =~ ^[a-f0-9]{8,64}$ ]]; then
        return 0
    fi
    error "Invalid snapshot ID format: $snapshot"
    return 1
}

validate_path() {
    local path="$1"
    local allow_nonexistent="${2:-false}"

    # Check for suspicious characters and patterns
    if [[ "$path" =~ [\;\`\$\(\)\{\}\|] ]] || [[ "$path" =~ '`' ]]; then
        error "Path contains forbidden characters: $path"
        return 1
    fi

    # Canonicalize path to prevent directory traversal
    if [[ -e "$path" ]]; then
        local canonical
        canonical="$(realpath -s "$path" 2>/dev/null)" || {
            error "Cannot resolve path: $path"
            return 1
        }
        # Update the path variable in the caller's context
        echo "$canonical"
    elif [[ "$allow_nonexistent" == "true" ]]; then
        # For nonexistent paths (like restore targets), validate parent directory
        local parent
        parent="$(dirname "$path")"
        if [[ -e "$parent" ]]; then
            local canonical_parent
            canonical_parent="$(realpath "$parent" 2>/dev/null)" || {
                error "Cannot resolve parent directory: $parent"
                return 1
            }
            echo "$canonical_parent/$(basename "$path")"
        else
            echo "$path"
        fi
    else
        error "Path does not exist: $path"
        return 1
    fi
    return 0
}

validate_pattern() {
    local pattern="$1"
    # Basic validation - prevent command injection characters
    if [[ "$pattern" =~ [\;\$\(\)\{\}\|] ]] || [[ "$pattern" =~ '`' ]]; then
        error "Pattern contains forbidden characters: $pattern"
        return 1
    fi
    return 0
}

safe_load_config() {
    local config_file="$1"

    # Whitelist of allowed configuration variables
    local -A allowed_vars=(
        [B2_ACCOUNT_ID]=1
        [B2_ACCOUNT_KEY]=1
        [RESTIC_REPOSITORY]=1
        [RESTIC_PASSWORD]=1
        [BACKUP_PATHS]=1
        [BACKUP_HOSTNAME]=1
        [BACKUP_TAGS]=1
        [LOG_DIR]=1
    )

    if [[ ! -f "$config_file" ]]; then
        return 0
    fi

    # Read config file line by line
    local line_num=0
    local in_array=false
    local array_name=""
    local -a array_values=()

    while IFS= read -r line || [[ -n "$line" ]]; do
        ((line_num++))

        # Skip empty lines and comments
        [[ -z "$line" ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue

        # Handle array declarations (BACKUP_PATH_TAGS)
        if [[ "$line" =~ ^[[:space:]]*BACKUP_PATH_TAGS[[:space:]]*=\([[:space:]]*$ ]]; then
            in_array=true
            array_name="BACKUP_PATH_TAGS"
            array_values=()
            continue
        fi

        # Handle array entries
        if [[ "$in_array" == true ]]; then
            if [[ "$line" =~ ^[[:space:]]*\)[[:space:]]*$ ]]; then
                # End of array
                in_array=false
                # Export array values
                BACKUP_PATH_TAGS=("${array_values[@]}")
                continue
            else
                # Array element - remove quotes and validate
                local cleaned
                cleaned=$(echo "$line" | sed 's/^[[:space:]]*"//; s/"[[:space:]]*$//')
                # Validate no code injection
                if [[ "$cleaned" =~ [\;\|] ]] || [[ "$cleaned" =~ '`' ]]; then
                    error "Config line $line_num contains forbidden characters: $line"
                    return 1
                fi
                array_values+=("$cleaned")
                continue
            fi
        fi

        # Handle regular variable assignments
        if [[ "$line" =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            local var_name="${BASH_REMATCH[1]}"
            local var_value="${BASH_REMATCH[2]}"

            # Check if variable is in whitelist
            if [[ -z "${allowed_vars[$var_name]:-}" ]]; then
                warn "Config line $line_num: Unknown variable '$var_name' (ignored)"
                continue
            fi

            # Remove surrounding quotes if present
            var_value=$(echo "$var_value" | sed 's/^"\(.*\)"$/\1/; s/^\x27\(.*\)\x27$/\1/')

            # Validate value doesn't contain code injection attempts
            # Allow $( ) for hostname but validate it's safe
            if [[ "$var_value" =~ \$\(hostname\) ]]; then
                # Safe pattern - allow $(hostname)
                :
            elif [[ "$var_value" =~ [\;\|] ]] || [[ "$var_value" =~ '`' ]] || [[ "$var_value" =~ \$\([^\)] ]]; then
                error "Config line $line_num contains forbidden characters or command substitution: $line"
                return 1
            fi

            # Export the validated variable
            export "$var_name=$var_value"
        else
            warn "Config line $line_num: Invalid format (ignored)"
        fi
    done < "$config_file"

    return 0
}

show_help() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

Restic backup and restore script with B2 backend support.

MODES:
    backup          Perform backup (default mode)
    restore         Restore files from backup

BACKUP OPTIONS:
    -p, --path PATH         Add a path to backup (can be used multiple times)
    -t, --tag TAG           Add a custom tag (can be used multiple times)
    -h, --help              Show this help message

    Note: If no paths specified, uses BACKUP_PATHS from config

RESTORE OPTIONS:
    -r, --restore PATH     Path to restore (file or directory in backup)
    -t, --target PATH      Destination path for restore
    -S, --snapshot ID      Snapshot ID to restore from (default: latest)
    -H, --from-host HOST   Restore from a different host's repository
    -l, --list             List available snapshots
    -b, --browse [ID]      Browse files in a snapshot (default: latest)
    -f, --find PATTERN     Find files matching pattern in backup
    -h, --help             Show this help message

EXAMPLES:
    # Backup using paths from config
    $(basename "$0")

    # Backup specific paths
    $(basename "$0") backup --path /home/user --path /etc

    # Backup with custom tags
    $(basename "$0") backup --tag production --tag database

    # List snapshots (shows all hosts/tags)
    $(basename "$0") restore --list

    # Browse files in latest snapshot
    $(basename "$0") restore --browse

    # Browse files in specific snapshot
    $(basename "$0") restore --browse abc123

    # Find files by name pattern
    $(basename "$0") restore --find "*.txt"
    $(basename "$0") restore --find "document"

    # Restore specific file to current directory
    $(basename "$0") restore --restore /path/to/file.txt --target ./

    # Restore directory from specific snapshot
    $(basename "$0") restore --restore /home/user/documents --target /tmp/restored --snapshot abc123

    # Restore from a different host (if repositories are organized by hostname)
    $(basename "$0") restore --from-host server1 --restore /etc/nginx --target /tmp/nginx-config

    # List snapshots from another host
    $(basename "$0") restore --from-host server2 --list

TAGGING CONFIGURATION:
    Global Tags (applied to all backups):
        BACKUP_TAGS="production server database"

    Per-Path Tags (each path backed up separately with specific tags):
        BACKUP_PATH_TAGS=(
            "/home:personal,documents"
            "/etc:system,config"
            "/var/www:webserver,nginx"
            "/var/lib/mysql:database,critical"
        )

    Note: Per-path tags are combined with global tags and hostname tag.
          Each path creates a separate snapshot when using BACKUP_PATH_TAGS.

MULTI-HOST SETUP:
    Each host should have its own config file with a unique repository path:

    Server 1 (~/.config/restic/env):
        RESTIC_REPOSITORY="b2:my-bucket:backups/server1"
        BACKUP_TAGS="production webserver"
        BACKUP_PATH_TAGS=(
            "/var/www:nginx,websites"
            "/etc:config"
        )

    Server 2 (~/.config/restic/env):
        RESTIC_REPOSITORY="b2:my-bucket:backups/server2"
        BACKUP_TAGS="production database"
        BACKUP_PATH_TAGS=(
            "/var/lib/mysql:database,critical"
            "/home:users"
        )

    Workstation (~/.config/restic/env):
        RESTIC_REPOSITORY="b2:my-bucket:backups/workstation"
        BACKUP_PATHS="/home/user /home/user/Documents"
        BACKUP_TAGS="personal development"

    All backups are tagged with hostname automatically for easy filtering.

    CROSS-HOST RESTORE:
    To restore from another host's backup (e.g., when a server is down):
        # On any host, restore from server1's backup
        $(basename "$0") restore --from-host server1 --restore /var/www --target /tmp/restored

        # List what's available on server2 from any machine
        $(basename "$0") restore --from-host server2 --list

    Note: All hosts should use the same B2 bucket and credentials for this to work.

ENVIRONMENT VARIABLES:
    B2_ACCOUNT_ID          Backblaze B2 account ID
    B2_ACCOUNT_KEY         Backblaze B2 application key
    RESTIC_REPOSITORY      Repository location (e.g., b2:bucket:backups/hostname)
    RESTIC_PASSWORD        Repository password
    BACKUP_PATHS           Paths to backup together (space-separated)
    BACKUP_PATH_TAGS       Array of paths with tags ("path:tag1,tag2")
    BACKUP_HOSTNAME        Hostname tag (default: system hostname)
    BACKUP_TAGS            Global tags applied to all backups (space-separated)
    LOG_DIR                Log directory (default: ~/.config/restic/logs)

EOF
}

check_prerequisites() {
    # Security checks first
    # 1. Check this script isn't world-writable
    local script_path
    script_path="$(realpath "${BASH_SOURCE[0]}")"
    if [[ -f "$script_path" ]]; then
        local script_perms
        script_perms=$(stat -c "%a" "$script_path" 2>/dev/null || stat -f "%Lp" "$script_path" 2>/dev/null)
        # Check if world-writable (last digit should not be 2, 3, 6, or 7)
        if [[ "${script_perms: -1}" =~ [2367] ]]; then
            error "SECURITY: Script is world-writable: $script_path"
            error "Fix with: chmod o-w '$script_path'"
            exit 1
        fi
    fi

    # 2. Check config file permissions and ownership
    if [[ -f "$CONFIG_FILE" ]]; then
        # Get file permissions
        local config_perms
        config_perms=$(stat -c "%a" "$CONFIG_FILE" 2>/dev/null || stat -f "%Lp" "$CONFIG_FILE" 2>/dev/null)

        # Config file should be 600 or 400 (no group/world access)
        if [[ ! "$config_perms" =~ ^[64]00$ ]]; then
            error "SECURITY: Config file has insecure permissions: $config_perms"
            error "Config file: $CONFIG_FILE"
            error "Fix with: chmod 600 '$CONFIG_FILE'"
            exit 1
        fi

        # Check config file ownership (should match the original user, not root)
        local expected_user
        if [[ -n "${SUDO_USER:-}" ]]; then
            expected_user="$SUDO_USER"
        else
            expected_user="$(whoami)"
        fi

        local config_owner
        config_owner=$(stat -c "%U" "$CONFIG_FILE" 2>/dev/null || stat -f "%Su" "$CONFIG_FILE" 2>/dev/null)

        if [[ "$config_owner" != "$expected_user" ]] && [[ "$config_owner" != "root" ]]; then
            warn "Config file owner ($config_owner) doesn't match expected user ($expected_user)"
        fi
    fi

    # Check if restic is installed
    if ! command -v restic &> /dev/null; then
        error "restic is not installed. Please install it first."
        error "Visit: https://restic.readthedocs.io/en/stable/020_installation.html"
        exit 1
    fi

    # Check required environment variables
    local missing_vars=()
    [[ -z "${B2_ACCOUNT_ID:-}" ]] && missing_vars+=("B2_ACCOUNT_ID")
    [[ -z "${B2_ACCOUNT_KEY:-}" ]] && missing_vars+=("B2_ACCOUNT_KEY")
    [[ -z "${RESTIC_REPOSITORY:-}" ]] && missing_vars+=("RESTIC_REPOSITORY")
    [[ -z "${RESTIC_PASSWORD:-}" ]] && missing_vars+=("RESTIC_PASSWORD")

    if [[ ${#missing_vars[@]} -gt 0 ]]; then
        error "Missing required environment variables: ${missing_vars[*]}"
        error "Please set them or create a config file at: $CONFIG_FILE"
        error "See --help for more information"
        exit 1
    fi

    # Create log directory if it doesn't exist (with proper permissions)
    if [[ ! -d "$LOG_DIR" ]]; then
        mkdir -p "$LOG_DIR"
        chmod 700 "$LOG_DIR"
        # If running as root via sudo, set ownership to the original user
        if [[ -n "${SUDO_USER:-}" ]]; then
            chown "$SUDO_USER:$SUDO_USER" "$LOG_DIR"
        fi
    fi

    # Ensure log file is writable with secure permissions
    touch "$LOG_FILE" 2>/dev/null || {
        error "Cannot create log file: $LOG_FILE"
        exit 1
    }
    chmod 600 "$LOG_FILE"
    # If running as root via sudo, set ownership to the original user
    if [[ -n "${SUDO_USER:-}" ]]; then
        chown "$SUDO_USER:$SUDO_USER" "$LOG_FILE"
    fi

    # Check if repository is initialized
    if ! restic snapshots &> /dev/null; then
        warn "Repository not initialized or not accessible"
        read -p "Initialize repository now? (y/N): " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            log "Initializing repository..."
            restic init
        else
            error "Cannot proceed without initialized repository"
            exit 1
        fi
    fi
}

backup_mode() {
    local -a custom_paths=()
    local -a custom_tags=()
    local use_path_tags=false

    # Parse backup-mode arguments first
    while [[ $# -gt 0 ]]; do
        case $1 in
            -p|--path)
                custom_paths+=("$2")
                shift 2
                ;;
            -t|--tag)
                custom_tags+=("$2")
                shift 2
                ;;
            *)
                error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    log "Starting backup from host: $BACKUP_HOSTNAME"
    log "Repository: $RESTIC_REPOSITORY"
    log "Running as: $(whoami) (UID: $EUID)"

    # Check if we should use per-path tags
    if [[ ${#custom_paths[@]} -eq 0 && ${#BACKUP_PATH_TAGS[@]} -gt 0 ]]; then
        use_path_tags=true
        backup_with_path_tags
    else
        backup_all_paths_together
    fi

    # Apply retention policy (per host)
    log "Applying retention policy for host: $BACKUP_HOSTNAME..."
    if restic forget \
        --tag "hostname:$BACKUP_HOSTNAME" \
        --keep-daily 7 \
        --keep-weekly 4 \
        --keep-monthly 12 \
        --keep-yearly 3 \
        --prune \
        --verbose 2>&1 | tee -a "$LOG_FILE"; then
        log "Retention policy applied successfully"
    else
        error "Retention policy failed with exit code $?"
        exit 1
    fi

    log "All operations completed at $(date)"
}

backup_all_paths_together() {
    local -a paths=()
    local -a tags=()

    # Use custom paths if provided, otherwise use config paths
    if [[ ${#custom_paths[@]} -gt 0 ]]; then
        paths=("${custom_paths[@]}")
    else
        # Convert BACKUP_PATHS string to array (handles space-separated paths)
        read -ra paths <<< "$BACKUP_PATHS"
    fi

    # Validate that we have at least one path
    if [[ ${#paths[@]} -eq 0 ]]; then
        error "No backup paths specified. Set BACKUP_PATHS in config or use --path"
        exit 1
    fi

    # Build tags array: always include hostname, then custom tags
    tags=("hostname:$BACKUP_HOSTNAME")

    # Add global tags from config
    if [[ -n "$BACKUP_TAGS" ]]; then
        read -ra config_tags <<< "$BACKUP_TAGS"
        for tag in "${config_tags[@]}"; do
            tags+=("$tag")
        done
    fi

    # Add command-line tags
    for tag in "${custom_tags[@]}"; do
        tags+=("$tag")
    done

    log "Backing up ${#paths[@]} path(s) together:"
    local -a validated_paths=()
    for path in "${paths[@]}"; do
        local canonical_path
        if ! canonical_path=$(validate_path "$path" false); then
            error "Invalid backup path: $path"
            exit 1
        fi
        validated_paths+=("$canonical_path")
        log "  - $canonical_path"
    done
    paths=("${validated_paths[@]}")

    log "Tags: ${tags[*]}"

    # Build restic backup command with all paths and tags
    local -a backup_cmd=(restic backup)
    for path in "${paths[@]}"; do
        backup_cmd+=("$path")
    done
    backup_cmd+=(--verbose)
    for tag in "${tags[@]}"; do
        backup_cmd+=(--tag "$tag")
    done

    # Perform backup with proper error handling
    set +e
    "${backup_cmd[@]}" 2>&1 | tee -a "$LOG_FILE"
    local exit_code=$?
    set -e

    if [[ $exit_code -eq 0 ]]; then
        log "Backup completed successfully"
    else
        error "Backup failed with exit code $exit_code"
        exit 1
    fi
}

backup_with_path_tags() {
    log "Using per-path tags configuration"
    log "Total paths to backup: ${#BACKUP_PATH_TAGS[@]}"

    local backup_count=0
    local failed_count=0

    # Process each path with its specific tags
    for path_entry in "${BACKUP_PATH_TAGS[@]}"; do
        local path=""
        local -a path_tags=()
        local -a all_tags=()

        # Parse path:tag1,tag2,tag3 format
        if [[ "$path_entry" =~ ^([^:]+):(.+)$ ]]; then
            path="${BASH_REMATCH[1]}"
            IFS=',' read -ra path_tags <<< "${BASH_REMATCH[2]}"
        else
            # No tags specified, just a path
            path="$path_entry"
        fi

        # Validate and canonicalize path
        local canonical_path
        if ! canonical_path=$(validate_path "$path" false); then
            error "Invalid backup path: $path"
            ((failed_count++))
            continue
        fi
        path="$canonical_path"

        # Build tags: hostname + global tags + path-specific tags + command-line tags
        all_tags=("hostname:$BACKUP_HOSTNAME")

        # Add global tags from config
        if [[ -n "$BACKUP_TAGS" ]]; then
            read -ra global_tags <<< "$BACKUP_TAGS"
            all_tags+=("${global_tags[@]}")
        fi

        # Add path-specific tags
        if [[ ${#path_tags[@]} -gt 0 ]]; then
            all_tags+=("${path_tags[@]}")
        fi

        # Add command-line tags
        if [[ ${#custom_tags[@]} -gt 0 ]]; then
            all_tags+=("${custom_tags[@]}")
        fi

        log ""
        log "Backing up: $path"
        log "  Tags: ${all_tags[*]}"

        # Build restic backup command with tags
        local -a backup_cmd=(restic backup "$path" --verbose)
        for tag in "${all_tags[@]}"; do
            backup_cmd+=(--tag "$tag")
        done

        # Execute backup command with proper error handling
        # Disable exit-on-error temporarily for this command
        set +e
        "${backup_cmd[@]}" 2>&1 | tee -a "$LOG_FILE"
        local exit_code=$?
        set -e

        if [[ $exit_code -eq 0 ]]; then
            backup_count=$((backup_count + 1))
            log "  ✓ Backup successful ($backup_count of ${#BACKUP_PATH_TAGS[@]})"
        else
            error "  ✗ Backup failed for: $path (exit code: $exit_code)"
            failed_count=$((failed_count + 1))
        fi
    done

    log ""
    log "Summary: $backup_count successful, $failed_count failed"

    if [[ $failed_count -gt 0 ]]; then
        error "Some backups failed"
        exit 1
    fi
}

restore_mode() {
    local restore_path=""
    local target_path=""
    local snapshot_id="latest"
    local from_host=""
    local list_snapshots=false
    local browse_snapshot=""
    local browse_mode=false
    local find_pattern=""

    # Parse restore-specific arguments
    while [[ $# -gt 0 ]]; do
        case $1 in
            -r|--restore)
                restore_path="$2"
                shift 2
                ;;
            -t|--target)
                target_path="$2"
                shift 2
                ;;
            -S|--snapshot)
                snapshot_id="$2"
                shift 2
                ;;
            -H|--from-host)
                from_host="$2"
                shift 2
                ;;
            -l|--list)
                list_snapshots=true
                shift
                ;;
            -b|--browse)
                browse_mode=true
                # Check if next argument exists and is not a flag
                if [[ $# -gt 1 && ! "$2" =~ ^- ]]; then
                    browse_snapshot="$2"
                    shift 2
                else
                    browse_snapshot="latest"
                    shift
                fi
                ;;
            -f|--find)
                find_pattern="$2"
                shift 2
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            *)
                error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    # Handle cross-host restore by modifying repository path
    if [[ -n "$from_host" ]]; then
        # Validate hostname format
        if [[ ! "$from_host" =~ ^[a-zA-Z0-9._-]+$ ]]; then
            error "Invalid hostname format: $from_host"
            exit 1
        fi

        # Check if repository path contains a hostname pattern
        if [[ "$RESTIC_REPOSITORY" =~ (.*/)([^/]+)$ ]]; then
            local repo_base="${BASH_REMATCH[1]}"
            local current_host="${BASH_REMATCH[2]}"
            local new_repo="${repo_base}${from_host}"

            log "Switching repository from '$current_host' to '$from_host'"
            log "Original repository: $RESTIC_REPOSITORY"
            log "Target repository: $new_repo"

            # Temporarily override RESTIC_REPOSITORY for this restore session
            export RESTIC_REPOSITORY="$new_repo"
        else
            warn "Repository path doesn't appear to include hostname: $RESTIC_REPOSITORY"
            warn "The --from-host option works best with per-host repository paths"
        fi
    fi

    # List snapshots if requested
    if [[ "$list_snapshots" == true ]]; then
        log "Available snapshots:"
        restic snapshots
        exit 0
    fi

    # Browse files in snapshot if requested
    if [[ "$browse_mode" == true ]]; then
        # Validate snapshot ID
        if ! validate_snapshot_id "$browse_snapshot"; then
            exit 1
        fi
        log "Browsing files in snapshot: $browse_snapshot"
        restic ls "$browse_snapshot" --long
        exit 0
    fi

    # Find files by pattern if requested
    if [[ -n "$find_pattern" ]]; then
        # Validate pattern for safety
        if ! validate_pattern "$find_pattern"; then
            exit 1
        fi
        log "Searching for files matching: $find_pattern"
        restic find "$find_pattern"
        exit 0
    fi

    # Validate restore arguments
    if [[ -z "$restore_path" ]]; then
        error "Restore path is required. Use --restore <path>"
        show_help
        exit 1
    fi

    if [[ -z "$target_path" ]]; then
        error "Target path is required. Use --target <destination>"
        show_help
        exit 1
    fi

    # Validate snapshot ID
    if ! validate_snapshot_id "$snapshot_id"; then
        exit 1
    fi

    # Validate restore_path format (it's a path within the backup, not necessarily on disk)
    if ! validate_pattern "$restore_path"; then
        error "Invalid restore path format: $restore_path"
        exit 1
    fi

    # Validate and canonicalize target path (allow nonexistent for restore)
    local canonical_target
    if ! canonical_target=$(validate_path "$target_path" true); then
        error "Invalid target path: $target_path"
        exit 1
    fi
    target_path="$canonical_target"

    # Create target directory if it doesn't exist
    mkdir -p "$target_path"

    log "Restoring: $restore_path"
    log "From snapshot: $snapshot_id"
    log "To: $target_path"

    # Perform restore using array to prevent injection
    local -a restore_cmd=(restic restore "$snapshot_id" --target "$target_path" --include "$restore_path" --verbose)
    if "${restore_cmd[@]}" 2>&1 | tee -a "$LOG_FILE"; then
        log "Restore completed successfully"
    else
        error "Restore failed with exit code $?"
        exit 1
    fi
}

# ===== CONFIGURATION LOADING (after all functions are defined) =====

# Load configuration from file if it exists (using safe parser)
if ! safe_load_config "$CONFIG_FILE"; then
    error "Failed to load configuration file: $CONFIG_FILE"
    exit 1
fi

# Set hostname again after sourcing config (in case it was overridden)
BACKUP_HOSTNAME="${BACKUP_HOSTNAME:-$(hostname)}"

# Export B2 credentials (required for B2 backend)
export B2_ACCOUNT_ID
export B2_ACCOUNT_KEY
export RESTIC_REPOSITORY
export RESTIC_PASSWORD

# ===== MAIN SCRIPT =====

main() {
    local mode="backup"

    # Determine mode from first argument
    if [[ $# -gt 0 ]]; then
        case $1 in
            backup)
                mode="backup"
                shift
                ;;
            restore)
                mode="restore"
                shift
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
        esac
    fi

    # Run prerequisite checks
    check_prerequisites

    # Execute selected mode with remaining arguments
    if [[ "$mode" == "backup" ]]; then
        backup_mode "$@"
    elif [[ "$mode" == "restore" ]]; then
        restore_mode "$@"
    fi
}

# Run main function with all arguments
main "$@"
