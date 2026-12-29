/// Replaces the installed app after it quits. Arguments: the app's pid, the new app, where to keep the previous app (both
/// in the staging folder), the log, and the install path.
public enum UpdateSwap {
    public static let script = """
    #!/bin/sh
    pid="$1"; new="$2"; previous="$3"; log="$4"; target="$5"
    note() { echo "$(date '+%Y-%m-%dT%H:%M:%S') swap: $1" >> "$log"; }
    while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
    note "app pid $pid exited"
    # Checked before anything moves, so a bad app never takes the place of a good one.
    if ! codesign --verify --deep --strict "$new" 2>>"$log"; then
        note "the new app failed the signature check; keeping the current app"
    else
        if [ -e "$target" ]; then
            mv "$target" "$previous" || { note "could not move the current app aside; relaunching it"; open "$target"; exit 1; }
            note "moved current app to $previous"
        fi
        if mv "$new" "$target"; then
            note "installed new app at $target"
        else
            [ -e "$previous" ] || { note "could not move the new app into place; there was no app there before"; exit 1; }
            note "could not move the new app into place; restoring the previous app"
            # A move that stopped halfway goes first: mv would put the previous app inside it.
            [ -e "$target" ] && mv "$target" "$previous.partial"
            if [ -e "$target" ] || ! mv "$previous" "$target"; then
                # The staging folder now holds the only good copy. Opened from there, Jot offers to move itself to Applications.
                note "could not restore the previous app; it is kept at $previous"
                open "$previous"
                exit 1
            fi
        fi
    fi
    # The staging folder holds the zip, this script and the previous app, which goes only once the installed one has launched.
    open "$target" || { note "could not open $target; keeping $(dirname "$new")"; exit 1; }
    note "launched $target"
    rm -rf "$(dirname "$new")" && note "removed the staging folder"
    """
}
