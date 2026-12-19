BEGIN { FS = "\t" }
NR == FNR { if ($3 == "installed") installed[$1] = $2; next }
$3 == "installed" && installed[$1] != $2 {
    change = $1 ": " $2 " -> " ($1 in installed ? installed[$1] : "not installed")
    # Podman dependencies pull in the Noble shadow security update.
    if (($1 == "login" || $1 == "passwd") &&
        $2 == "1:4.13+dfsg1-4ubuntu3.2" && installed[$1] == "1:4.13+dfsg1-4ubuntu3.4") {
        print "Allowed stock package security update: " change
        next
    }
    print "Stock package changed: " change > "/dev/stderr"
    failed = 1
}
END { exit failed }
