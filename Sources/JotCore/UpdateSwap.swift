/// Replaces the installed app after it quits. Arguments: the app's pid, the new app, where to keep the previous app (both
/// in the staging folder), the log, and the install path.
public enum UpdateSwap {
    public static let script = """
    #!/bin/sh
    pid="$1"; new="$2"; previous="$3"; log="$4"; target="$5"
    note() { echo "$(date '+%Y-%m-%dT%H:%M:%S') swap: $1" >> "$log"; }
    while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
    note "app pid $pid exited"
    if [ -e "$target" ]; then
        mv "$target" "$previous" || { note "could not move the current app aside; relaunching it"; open "$target"; exit 1; }
        note "moved current app to $previous"
    fi
    if mv "$new" "$target" && codesign --verify --deep --strict "$target" 2>>"$log"; then
        note "installed new app at $target"
    else
        note "could not install the new app, or it failed the signature check; restoring the previous app"
        # Whatever is there now must go first: mv would put the previous app inside it.
        [ -e "$target" ] && mv "$target" "$previous.rejected"
        if [ -e "$target" ] || ! mv "$previous" "$target"; then
            # The staging folder now holds the only good copy. Opened from there, Jot offers to move itself to Applications.
            note "could not restore the previous app; it is kept at $previous"
            open "$previous"
            exit 1
        fi
        note "restored the previous app"
    fi
    open "$target" && note "launched $target"
    # The staging folder holds the zip, this script, and the previous or rejected app. A good app is in place by now.
    rm -rf "$(dirname "$new")" && note "removed the staging folder"
    """
}
