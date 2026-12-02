#!/usr/bin/env julia
"""
Parse a pasted bookmaker odds sheet (Oddschecker or Bet365) and write it to the
PostgreSQL `odds` table (or Arrow snapshot when `VELOGAMES_BACKEND=arrow`),
preserving exact paste `row_order`, immutable printed `rider`, and
`riderkey = createkey(rider)`.

Usage:
    julia --project scripts/import_odds.jl --race=PCS_SLUG --year=YYYY [--market=winner] [FILE]

If FILE is omitted, reads from stdin (e.g. `pbpaste | julia --project scripts/import_odds.jl ...`).
Valid markets: winner (default), points, kom, stagewin.
"""

using Velogames, DataFrames

function usage()
    println(
        strip(
            """
            Usage:
              julia --project scripts/import_odds.jl --race=PCS_SLUG --year=YYYY [--market=winner] [FILE]

            Markets: winner (default), points, kom, stagewin
            """,
        ),
    )
end

function main(args)
    race = ""
    year = 0
    market = "winner"
    file = ""
    for arg in args
        if startswith(arg, "--race=")
            race = String(split(arg, "="; limit = 2)[2])
        elseif startswith(arg, "--year=")
            year = parse(Int, split(arg, "="; limit = 2)[2])
        elseif startswith(arg, "--market=")
            market = String(split(arg, "="; limit = 2)[2])
        elseif arg in ("-h", "--help")
            usage()
            return 0
        elseif !startswith(arg, "-") && isempty(file)
            file = arg
        else
            println(stderr, "import_odds.jl: unrecognised argument $(repr(arg))")
            usage()
            return 2
        end
    end

    if isempty(race) || year == 0
        println(stderr, "import_odds.jl: --race= and --year= are required")
        usage()
        return 2
    end

    df = if isempty(file)
        text = read(stdin, String)
        import_odds(text, race, year; market = market, source_url = "stdin")
    else
        import_odds_file(file, race, year; market = market)
    end

    println("Imported $(nrow(df)) rows into odds ($market) for $race $year.")
    return 0
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(main(ARGS))
end
