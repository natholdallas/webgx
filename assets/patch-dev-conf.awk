# Rewrite the dev-only keys of the local conf.toml (never deployed):
#
#   [app]       port = "<api_port>"
#   [cors]      dev = [...]  ensure required origins (existing entries kept)
#
# Anything unexpected in the structure is a hard failure: guessing here would
# silently patch the wrong key or drop a CORS origin.
#
# Invoked as: awk -v api_port=20800 -v origins="o1 o2 ..." \
#                  -f assets/patch-dev-conf.awk conf.toml > conf.toml.patched

function trim(s) {
    sub(/^[ \t]+/, "", s)
    sub(/[ \t]+$/, "", s)
    return s
}

function die(msg) {
    printf "patch-dev-conf: %s\n", msg > "/dev/stderr"
    exit 2
}

function add_origin(v) {
    if (v in seen) return
    seen[v] = 1
    order[++n_origins] = v
}

# Parse the text after '[' (or a continuation line) of the dev array.
# Strings are single-line; anything but whitespace, commas, comments and the
# closing ']' outside a string is rejected.
function parse_array_text(t,   i, c, buf, in_q, esc) {
    for (i = 1; i <= length(t); i++) {
        c = substr(t, i, 1)
        if (in_q) {
            if (esc) {
                buf = buf c
                esc = 0
                continue
            }
            if (c == "\\") {
                buf = buf c
                esc = 1
                continue
            }
            if (c == "\"") {
                add_origin(buf)
                buf = ""
                in_q = 0
                continue
            }
            buf = buf c
            continue
        }
        if (c == "\"") {
            in_q = 1
            buf = ""
            continue
        }
        if (c == "#") break
        if (c == "]") {
            arr_done = 1
            break
        }
        if (c == " " || c == "\t" || c == "\r" || c == ",") continue
        die("unexpected token in [cors] dev array")
    }
    if (in_q) die("unterminated string in [cors] dev array")
    return arr_done
}

function flush_dev(   i) {
    for (i = 1; i <= n_required; i++) add_origin(required[i])
    if (n_origins == 0) die("[cors] dev has no origins")
    print "dev = ["
    for (i = 1; i <= n_origins; i++) {
        if (i < n_origins) print "  \"" order[i] "\","
        else print "  \"" order[i] "\""
    }
    print "]"
}

BEGIN {
    if (api_port == "") die("api_port is required")
    if (api_port !~ /^[0-9]+$/) die("api_port must be numeric")
    n_required = split(origins, required, " ")
    for (i = 1; i <= n_required; i++) if (required[i] == "") die("empty origin in origins")
    sect = ""
    app_seen = 0
    port_seen = 0
    cors_seen = 0
    dev_seen = 0
    arr_active = 0
    arr_done = 0
}

{
    line = $0
    t = trim(line)
    if (t ~ /^\[/) {
        if (arr_active) die("[cors] dev array is not closed before a new section")
        hdr = t
        sub(/#.*/, "", hdr)
        gsub(/[][[:space:]]/, "", hdr)
        sect = hdr
        if (sect == "app") app_seen = 1
        if (sect == "cors") cors_seen = 1
        print line
        next
    }
    if (sect == "app") {
        if (t ~ /^port[ \t]*=/) {
            if (port_seen) die("duplicate [app] port")
            print "port = \"" api_port "\""
            port_seen = 1
            next
        }
        print line
        next
    }
    if (sect == "cors") {
        if (arr_active) {
            arr_done = 0
            parse_array_text(t)
            if (arr_done) {
                flush_dev()
                arr_active = 0
            }
            next
        }
        if (t ~ /^dev[ \t]*=/) {
            if (dev_seen) die("duplicate [cors] dev")
            dev_seen = 1
            rest = t
            sub(/^dev[ \t]*=[ \t]*/, "", rest)
            if (rest !~ /^\[/) die("conf.toml [cors] dev must be an array")
            sub(/^\[/, "", rest)
            arr_done = 0
            parse_array_text(rest)
            if (arr_done) flush_dev()
            else arr_active = 1
            next
        }
        print line
        next
    }
    print line
}

END {
    if (arr_active) die("[cors] dev array is not closed at EOF")
    if (!app_seen) die("conf.toml has no [app] section")
    if (!port_seen) die("conf.toml has no [app] port key")
    if (!cors_seen) die("conf.toml has no [cors] section")
    if (!dev_seen) die("conf.toml has no [cors] dev key")
}
