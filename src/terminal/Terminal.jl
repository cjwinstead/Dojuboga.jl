"""
    Dojuboga.Terminal

Full-screen terminal front end (ANSI, keyboard only; works over ssh).
It is written purely against the exported front-end API of `Dojuboga`
(`using ..Dojuboga` only), exactly like an external add-on would be.
"""
module Terminal

using ..Dojuboga
import REPL, TOML

export play_terminal

# --- key bindings ------------------------------------------------------------------
#
# A key is a `Char` ('q', 'Q', ' ', '?') or one of the special-key symbols below.
# Ctrl-C and Ctrl-D always quit and cannot be rebound.

const SPECIAL_KEYS = (:up, :down, :left, :right, :tab, :backtab,
                      :enter, :esc, :backspace, :delete)

"Default bindings: action => keys. Every action the terminal game knows is listed."
const DEFAULT_KEYS = Dict{Symbol,Vector{Any}}(
    :up        => [:up, 'k'],         :down    => [:down, 'j'],
    :left      => [:left, 'h'],       :right   => [:right, 'l'],
    :next      => [:tab, 'n'],        :prev    => [:backtab, 'p'],
    :turn      => ['r'],              :turn_back => ['R'],
    :act       => [:enter, ' '],      :remove  => ['x', :backspace, :delete],
    :drop      => [:esc],             :hint    => ['?'],
    :clear     => ['c'],              :reveal  => ['S'],
    :new       => ['N'],
    :easy      => ['1'], :medium => ['2'], :hard => ['3'], :expert => ['4'],
    :quit      => ['q'])

const KEY_NAMES = Dict{Any,String}(
    :up => "↑", :down => "↓", :left => "←", :right => "→", :tab => "Tab",
    :backtab => "Shift-Tab", :enter => "Enter", :esc => "Esc",
    :backspace => "Backspace", :delete => "Delete", ' ' => "Space")

const NAMED_KEYS = Dict{String,Any}(
    "up" => :up, "down" => :down, "left" => :left, "right" => :right,
    "tab" => :tab, "shift-tab" => :backtab, "backtab" => :backtab,
    "enter" => :enter, "return" => :enter, "esc" => :esc, "escape" => :esc,
    "backspace" => :backspace, "delete" => :delete, "del" => :delete,
    "space" => ' ')

keyname(k) = get(KEY_NAMES, k, string(k))

"Normalise one key spec (Char, Symbol or String) to what `readkey` returns."
function parsekey(k)
    if k isa AbstractString
        length(k) == 1 && return parsekey(only(k))
        haskey(NAMED_KEYS, lowercase(k)) && return NAMED_KEYS[lowercase(k)]
        throw(ArgumentError("unknown key \"$k\"; use a single character or one of: " *
                            join(sort!(collect(keys(NAMED_KEYS))), ", ")))
    elseif k isa Char
        k in ('\x03', '\x04') && throw(ArgumentError("Ctrl-C and Ctrl-D always quit and cannot be rebound"))
        k in ('\r', '\n') && return :enter
        k == '\t' && return :tab
        k == '\e' && return :esc
        k in ('\x7f', '\b') && return :backspace
        return k
    elseif k isa Symbol && k in SPECIAL_KEYS
        return k
    end
    throw(ArgumentError("unknown key $(repr(k)); special keys are " * join(SPECIAL_KEYS, ", ")))
end

"""
    Keymap

Key bindings for the terminal game: `bindings` maps action => keys (in display
order) and `lookup` maps key => action. Build one with [`keymap`](@ref).
"""
struct Keymap
    bindings::Dict{Symbol,Vector{Any}}
    lookup::Dict{Any,Symbol}
end

"""
    keymap(overrides = Dict()) -> Keymap

The default bindings with `overrides` applied. Each override is
`action => key` or `action => [keys...]` and replaces all of that action's
keys; an empty list unbinds the action. Keys are characters (`'Q'`, `"Q"`)
or names (`"up"`, `"tab"`, `"shift-tab"`, `"enter"`, `"esc"`, `"space"`, …).
Throws `ArgumentError` for an unknown action or key, or a key bound twice.

    keymap(:quit => 'Q')                 # quit with Shift-Q only
    keymap(Dict("hint" => ["?", "H"]))   # string keys work too (as from TOML)
"""
keymap(overrides::Pair...) = keymap(Dict(overrides))
function keymap(overrides::AbstractDict = Dict())
    b = Dict(a => copy(ks) for (a, ks) in DEFAULT_KEYS)
    for (a, ks) in overrides
        act = Symbol(a)
        haskey(b, act) || throw(ArgumentError("unknown action \"$a\"; actions are " *
                                              join(sort!(collect(keys(DEFAULT_KEYS))), ", ")))
        b[act] = unique!(Any[parsekey(k) for k in (ks isa AbstractVector ? ks : [ks])])
    end
    lookup = Dict{Any,Symbol}()
    for act in sort!(collect(keys(b))), k in b[act]
        other = get(lookup, k, nothing)
        other === nothing ||
            throw(ArgumentError("key $(keyname(k)) is bound to both \"$other\" and \"$act\""))
        lookup[k] = act
    end
    Keymap(b, lookup)
end

"""
    keys_file() -> String

Where the terminal game looks for key overrides: `\$DOJUBOGA_KEYS` if set,
otherwise `keys.toml` in `\$XDG_CONFIG_HOME/dojuboga` (default `~/.config/dojuboga`).
"""
keys_file() = get(ENV, "DOJUBOGA_KEYS",
                  joinpath(get(ENV, "XDG_CONFIG_HOME", joinpath(homedir(), ".config")),
                           "dojuboga", "keys.toml"))

"""
    load_keys(path = keys_file()) -> Dict

Read key overrides from a TOML file (`action = "key"` or `action = ["key", …]`);
an empty `Dict` if the file does not exist.
"""
load_keys(path::AbstractString = keys_file()) =
    isfile(path) ? TOML.parsefile(path) : Dict{String,Any}()

# Board layout on the character grid: cell (r,c) occupies text row 2r and
# columns 4c-2 … 4c; column 4c+1 and row 2r+1 are "gaps". Gaps inside a region
# take the region's colour (regions read as blocks); the gap between the two
# halves of a placed domino shows a link (━ or ┃).

const PALETTE  = [217, 153, 183, 151, 222, 216, 159, 187, 193, 225]  # 256-colour pastels
const BLANK_BG = 254
const INK      = 16
const FITS     = 114
const BLOCKED  = 210
const OK_FG    = 28
const BAD_FG   = 160
const DOT_FG   = 244
const ARROWS   = ('→', '↓', '←', '↑')
const LETTERS  = collect("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

struct Glyph
    ch::Char
    fg::Int          # 256-colour index, -1 = terminal default
    bg::Int
    bold::Bool
    rev::Bool
end
Glyph(ch::Char) = Glyph(ch, -1, -1, false, false)

"View state: the game plus the things only this front end cares about."
mutable struct View
    game::Game
    cursor::Tuple{Int,Int}   # (row, col); may sit on a hole so every cell is reachable
    colors::Vector{Int}      # per region: background colour (256-colour index)
    level::Symbol            # level for the next new game
    color::Bool
    keys::Keymap
end

function View(g::Game; color::Bool = true, keys::Keymap = keymap())
    idx = region_colors(g, length(PALETTE))
    View(g, cell_coords(g, 1), [k == 0 ? BLANK_BG : PALETTE[k] for k in idx], level(g), color, keys)
end

"Board cell under the cursor (0 on a hole)."
curcell(v::View) = cell_at(v.game, v.cursor...)

center3(s) = length(s) >= 3 ? first(s, 3) : length(s) == 2 ? s * " " : " " * s * " "

# --- rendering -----------------------------------------------------------------

function sgr(g::Glyph, color::Bool)
    codes = ["0"]
    g.bold && push!(codes, "1")
    g.rev && push!(codes, "7")
    if color
        g.fg >= 0 && push!(codes, "38;5;$(g.fg)")
        g.bg >= 0 && push!(codes, "48;5;$(g.bg)")
    end
    "\e[" * join(codes, ';') * "m"
end

function glyphline(gs, color::Bool)
    io = IOBuffer(); last = nothing
    for g in gs
        st = (g.fg, g.bg, g.bold, g.rev)
        st != last && (print(io, sgr(g, color)); last = st)
        print(io, g.ch)
    end
    print(io, "\e[0m")
    String(take!(io))
end

"The board as a matrix of glyphs."
function board_canvas(v::View)
    g = v.game; (nr, nc) = board_size(g)
    cv = fill(Glyph(' '), 2nr + 1, 4nc + 1)
    rulecells = Dict(rule_cell(g, r) => r for r in 1:nregions(g) if rule_label(g, r) != "")
    cc = curcell(v)
    # ghost of the held domino, .a half on the cursor
    ghost = Dict{Int,Int}(); gbg = FITS
    pv = cc == 0 || is_solved(g) ? nothing : preview(g, cc)
    if pv !== nothing
        dom = dominoes(g)[held(g)]
        gbg = pv.fits ? FITS : BLOCKED
        ghost[pv.a] = dom.a
        pv.b != 0 && (ghost[pv.b] = dom.b)
    end
    bgof(i) = v.color ? v.colors[region_of(g, i)] : -1
    fg = v.color ? INK : -1
    put!(y, x, s, fg, bg, bold = false, rev = false) =
        for (k, ch) in enumerate(s)
            cv[y, x+k-1] = Glyph(ch, fg, bg, bold, rev)
        end
    for i in 1:ncells(g)
        (r, c) = cell_coords(g, i); y = 2r; x = 4c - 2
        p = pip_at(g, i)
        if haskey(ghost, i)
            txt = i == cc ? "[" * string(ghost[i]) * "]" : center3(string(ghost[i]))
            put!(y, x, txt, INK, v.color ? gbg : -1, true, !v.color)
        elseif p !== nothing
            put!(y, x, center3(string(p)), fg, bgof(i), true, i == cc)
        elseif haskey(rulecells, i)
            put!(y, x, center3(rule_label(g, rulecells[i])), fg, bgof(i), false, i == cc)
        else
            mark = v.color ? "·" : string(LETTERS[mod1(region_of(g, i), 52)])
            put!(y, x, center3(mark), v.color ? DOT_FG : -1, bgof(i), false, i == cc)
        end
    end
    cc == 0 && put!(2v.cursor[1], 4v.cursor[2] - 2, "[ ]", -1, -1)
    linked(i, j) = (domino_at(g, i) != 0 && domino_at(g, i) == domino_at(g, j)) ||
                   (haskey(ghost, i) && haskey(ghost, j))
    gapbg(i, j) = haskey(ghost, i) && haskey(ghost, j) ? (v.color ? gbg : -1) :
                  region_of(g, i) == region_of(g, j) ? bgof(i) : -1
    linkfg(bg) = bg < 0 ? -1 : INK      # on the terminal's own background use its text colour
    for i in 1:ncells(g)
        (r, c) = cell_coords(g, i)
        j = cell_at(g, r, c + 1)                                   # horizontal gap
        j != 0 && put!(2r, 4c + 1, linked(i, j) ? "━" : " ", linkfg(gapbg(i, j)), gapbg(i, j), true)
        j = cell_at(g, r + 1, c)                                   # vertical gap
        j != 0 && put!(2r + 1, 4c - 2, linked(i, j) ? " ┃ " : "   ", linkfg(gapbg(i, j)), gapbg(i, j), true)
        q = (cell_at(g, r, c + 1), cell_at(g, r + 1, c), cell_at(g, r + 1, c + 1))
        if all(!=(0), q) && all(k -> region_of(g, k) == region_of(g, i), q)   # corner
            put!(2r + 1, 4c + 1, " ", INK, bgof(i))
        end
    end
    cv
end

"Legend: one line per ruled region, top-to-bottom."
function legend_lines(v::View)
    g = v.game
    rs = sort!([r for r in 1:nregions(g) if rule_label(g, r) != ""];
               by = r -> cell_coords(g, rule_cell(g, r)))
    cur = curcell(v) == 0 ? 0 : region_of(g, curcell(v))
    map(rs) do r
        sw = v.color ? "\e[48;5;$(v.colors[r])m  \e[0m" : string(LETTERS[mod1(r, 52)], ":")
        st = region_state(g, r)
        mark = st == :ok  ? (v.color ? "\e[1;38;5;$(OK_FG)m✓\e[0m" : "✓") :
               st == :bad ? (v.color ? "\e[1;38;5;$(BAD_FG)m✗\e[0m" : "✗") : " "
        sw * " " * rpad(rule_label(g, r), 4) * mark * (r == cur ? " ◀" : "  ")
    end
end

# Help line items: (label, actions, joined). `joined` actions show as one run per
# alternative ("↑↓←→/kjhl"); otherwise each action's keys are listed in turn.
const HELP_ITEMS = [
    ("move", [:up, :down, :left, :right], true),
    ("pick domino", [:next, :prev], false),
    ("rotate", [:turn], false), ("rotate back", [:turn_back], false),
    ("place / pick up", [:act], false), ("remove", [:remove], false),
    ("drop", [:drop], false), ("hint", [:hint], false), ("clear", [:clear], false),
    ("solution", [:reveal], false), ("new game", [:new], false),
    ("easy…expert", [:easy, :medium, :hard, :expert], true), ("quit", [:quit], false)]

"Display text for the keys of `actions` (\"–\" if unbound)."
function keys_text(km::Keymap, actions, joined::Bool)
    ks = [km.bindings[a] for a in actions]
    if joined
        n = maximum(length, ks)
        alts = [join(i <= length(k) ? keyname(k[i]) : "" for k in ks) for i in 1:n]
        s = join(filter(!isempty, alts), "/")
    else
        s = join(filter(!isempty, [join(keyname.(k), "/") for k in ks]), " ")
    end
    isempty(s) ? "–" : s
end

"Help items wrapped to `width`."
function help_lines(km::Keymap, width::Int)
    items = [label * ": " * keys_text(km, acts, j) for (label, acts, j) in HELP_ITEMS]
    lines = String[]; cur = ""
    for it in items
        if !isempty(cur) && length(cur) + 3 + length(it) > width - 2
            push!(lines, cur); cur = it
        else
            cur = isempty(cur) ? it : cur * "   " * it
        end
    end
    isempty(cur) || push!(lines, cur)
    lines
end

"The whole screen as a string (each line ends with clear-to-end-of-line)."
function render(v::View; width::Int = 100)
    g = v.game; (nr, nc) = board_size(g)
    out = String[]
    push!(out, "\e[1m Dojuboga — $(level(g)) · $(ndominoes(g)) dominoes · rating $(round(Int, rating(g).score))\e[0m")
    push!(out, "")
    board = [" " * glyphline(row, v.color) for row in eachrow(board_canvas(v))]
    legend = legend_lines(v)
    h = length(board); ncol = max(1, cld(length(legend), h))
    for k in 1:h
        line = board[k]
        for col in 1:ncol
            idx = (col - 1) * h + k
            idx <= length(legend) && (line *= "   " * legend[idx])
        end
        push!(out, line)
    end
    cc = curcell(v)
    if cc == 0
        push!(out, " cursor: outside the board")
    else
        r = region_of(g, cc); n = length(region_cells(g, r))
        push!(out, " cursor region: " * (rule_label(g, r) == "" ? "blank (no rule)" : rule_label(g, r)) *
                   " · $n cell$(n == 1 ? "" : "s")")
    end
    push!(out, "")
    per = max(1, (width - 8) ÷ 6)
    intray = Set(tray(g))
    items = map(1:ndominoes(g)) do d
        dom = dominoes(g)[d]; txt = "[$(dom.a)|$(dom.b)]"
        d ∉ intray ? " "^5 : d == held(g) ? "\e[1;7m$txt\e[0m" : txt
    end
    for (k, chunk) in enumerate(Iterators.partition(items, per))
        push!(out, (k == 1 ? " tray: " : "       ") * join(chunk, " "))
    end
    if held(g) != 0
        dom = dominoes(g)[held(g)]
        push!(out, " holding [$(dom.a)|$(dom.b)]  $(dom.a) $(ARROWS[orientation(g)+1]) $(dom.b)" *
                   "   (the [bracketed] half goes on the cursor; " *
                   keys_text(v.keys, [:turn], false) * " rotates)")
    else
        push!(out, "")
    end
    push!(out, is_solved(g) && v.color ? " \e[1;38;5;$(OK_FG)m$(message(g))\e[0m" : " " * message(g))
    push!(out, "")
    append!(out, " \e[2m" .* help_lines(v.keys, width) .* "\e[0m")
    join(out .* "\e[K", "\r\n")
end

# --- input ---------------------------------------------------------------------------

"""
Read one key: a `Char`, or a Symbol for special keys. Ctrl-C, Ctrl-D and end
of input give `:interrupt`, which always quits.
"""
function readkey(io::IO)
    eof(io) && return :interrupt
    c = read(io, Char)
    if c == '\e'
        sleep(0.03)                                   # let the rest of a sequence arrive
        bytesavailable(io) == 0 && return :esc
        c2 = read(io, Char)
        if c2 == '[' || c2 == 'O'
            c3 = read(io, Char)
            c3 == 'A' && return :up
            c3 == 'B' && return :down
            c3 == 'C' && return :right
            c3 == 'D' && return :left
            c3 == 'Z' && return :backtab
            if isdigit(c3)                            # e.g. ESC [ 3 ~  (Delete)
                c4 = c3
                while c4 != '~' && bytesavailable(io) > 0
                    c4 = read(io, Char)
                end
                return c3 == '3' ? :delete : :unknown
            end
        end
        return :unknown
    end
    c in ('\r', '\n') && return :enter
    c == '\t' && return :tab
    c in ('\x7f', '\b') && return :backspace
    c in ('\x03', '\x04') && return :interrupt        # Ctrl-C, Ctrl-D
    c
end

"Move the cursor one step within the board's bounding box (holes included)."
function move!(v::View, dr::Int, dc::Int)
    (nr, nc) = board_size(v.game)
    v.cursor = (clamp(v.cursor[1] + dr, 1, nr), clamp(v.cursor[2] + dc, 1, nc))
end

"Apply one key. Returns `:quit`, `:new` (start a new game at `v.level`) or `:ok`."
function handle!(v::View, k)
    k == :interrupt && return :quit
    a = get(v.keys.lookup, k, nothing)
    a === nothing && return :ok
    g = v.game; cc = curcell(v)
    if a == :quit;          return :quit
    elseif a == :up;        move!(v, -1, 0)
    elseif a == :down;      move!(v, 1, 0)
    elseif a == :left;      move!(v, 0, -1)
    elseif a == :right;     move!(v, 0, 1)
    elseif a == :next;      hold_next!(g, 1)
    elseif a == :prev;      hold_next!(g, -1)
    elseif a == :turn;      turn!(g, 1)
    elseif a == :turn_back; turn!(g, -1)
    elseif a == :act;       cc != 0 && act!(g, cc)
    elseif a == :remove;    cc != 0 && remove!(g, cc)
    elseif a == :drop;      release!(g)
    elseif a == :hint;      hint!(g)
    elseif a == :clear;     clear!(g)
    elseif a == :reveal;    reveal!(g)
    elseif a == :new;       return :new
    elseif a in LEVELS;     v.level = a; return :new
    end
    :ok
end

"""
    play_terminal(level=:medium; seed=nothing, color=true, keys=load_keys())

Play full-screen in the terminal. Colour needs a 256-colour terminal; pass
`color=false` (or set `NO_COLOR`) for plain text with lettered regions.

`keys` overrides key bindings (see [`keymap`](@ref)); by default they are read
from `~/.config/dojuboga/keys.toml` if it exists, e.g. `quit = "Q"`.
"""
function play_terminal(lvl::Symbol = :medium; seed = nothing,
                       color::Bool = !haskey(ENV, "NO_COLOR"),
                       keys = load_keys(),
                       input::IO = stdin, output::IO = stdout)
    km = keys isa Keymap ? keys : keymap(keys)       # bad bindings fail before the screen changes
    term = REPL.Terminals.TTYTerminal(get(ENV, "TERM", "xterm"), input, output, stderr)
    tty = input isa Base.TTY
    tty && REPL.Terminals.raw!(term, true)
    print(output, "\e[?1049h\e[?25l\e[H\e[2J Generating $lvl puzzle…")
    try
        v = View(new_game(lvl; seed = seed); color = color, keys = km)
        while true
            width = output isa Base.TTY ? displaysize(output)[2] : 100
            print(output, "\e[H", render(v; width = width), "\e[J")
            res = handle!(v, readkey(input))
            res == :quit && break
            if res == :new
                print(output, "\e[H\e[2J Generating $(v.level) puzzle…")
                v = View(new_game(v.level); color = color, keys = km)
            end
        end
    finally
        print(output, "\e[0m\e[?25h\e[?1049l")
        tty && REPL.Terminals.raw!(term, false)
    end
    nothing
end

end # module
