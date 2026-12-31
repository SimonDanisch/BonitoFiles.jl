# ffmpeg and pdftoppm, which make the thumbnails of videos, PDFs and images the
# browser can't draw. They are 235 MB with their libraries, which most folders
# never need, so they are no dependencies: the ones installed on the machine are
# used, else they are fetched once, when the first such file is shown, into an
# environment of their own.

"""
    MediaTools(dir)

Finds and runs `ffmpeg` and `pdftoppm`. Those not installed on the machine are
fetched into the Julia environment `dir`. `status` says what is going on while
that is the case, "" otherwise.
"""
mutable struct MediaTools
    const dir::String
    const lock::ReentrantLock
    const commands::Dict{String,Cmd}
    const status::Observable{String}
    fetching::Bool
    # Not fetched again before this time (`time()`), after it failed.
    retry_at::Float64
end
MediaTools(dir::AbstractString) =
    MediaTools(String(dir), ReentrantLock(), Dict{String,Cmd}(), Observable(""), false, 0.0)

"How to run the tool `name`, or `nothing` while it isn't here."
function find_tool(t::MediaTools, name::String)
    @lock t.lock begin
        haskey(t.commands, name) && return t.commands[name]
        Sys.which(name) === nothing || return t.commands[name] = Cmd([name])
        merge!(t.commands, fetched_tools(t.dir))
        return get(t.commands, name, nothing)
    end
end

tools_file(dir::String) = joinpath(dir, "tools.toml")

# The tools fetched earlier. Their libraries come partly from the Julia that
# fetched them, so another version fetches again (what it has is not downloaded
# twice).
function fetched_tools(dir::String)
    isfile(tools_file(dir)) || return Dict{String,Cmd}()
    saved = TOML.parsefile(tools_file(dir))
    saved["julia"] == string(VERSION) || return Dict{String,Cmd}()
    return Dict{String,Cmd}(name => addenv(Cmd(String.(tool["exec"])), String.(tool["env"]))
                            for (name, tool) in saved["tools"] if isfile(first(tool["exec"])))
end

"""
    fetch_tools!(tools; retry_after = 600)

Fetch the tools in the background, unless that is running, or failed less than
`retry_after` seconds ago.
"""
function fetch_tools!(t::MediaTools; retry_after::Real = 600)
    @lock t.lock begin
        (t.fetching || time() < t.retry_at) && return nothing
        t.fetching = true
    end
    t.status[] = "Fetching the tools for thumbnails of videos and PDFs, once (235 MB)…"
    errormonitor(Threads.@spawn begin
        problem = try
            install_tools(t.dir)
            ""
        catch e
            e isa Union{ProcessFailedException,Base.IOError} || rethrow()
            @error "BonitoFiles: fetching ffmpeg and pdftoppm failed" dir = t.dir exception = (e, catch_backtrace())
            "No thumbnails of videos and PDFs: the tools for them could not be fetched."
        finally
            @lock t.lock begin
                t.fetching = false
                t.retry_at = time() + retry_after
            end
        end
        t.status[] = problem
    end)
    return nothing
end

# In a Julia process of its own: this one keeps its packages as they are. What
# Pkg says goes to the log. The file with the commands is written last, so it is
# there only when all of it worked.
function install_tools(dir::String)
    mkpath(dir)
    code = """
        import Pkg
        Pkg.add(["FFMPEG_jll", "Poppler_jll"])
        import FFMPEG_jll, Poppler_jll, TOML
        inherited = Set(string(k, '=', v) for (k, v) in ENV)
        tool(cmd) = Dict("exec" => cmd.exec, "env" => [e for e in cmd.env if !(e in inherited)])
        open(ARGS[1] * ".part", "w") do io
            TOML.print(io, Dict("julia" => string(VERSION),
                "tools" => Dict("ffmpeg" => tool(FFMPEG_jll.ffmpeg()), "pdftoppm" => tool(Poppler_jll.pdftoppm()))))
        end
        mv(ARGS[1] * ".part", ARGS[1]; force = true)
        """
    julia = addenv(`$(Base.julia_cmd()) --startup-file=no --project=$dir -e $code $(tools_file(dir))`,
                   "JULIA_LOAD_PATH" => join(("@", "@stdlib"), Sys.iswindows() ? ';' : ':'))
    run(pipeline(julia; stdin = devnull, stdout = stderr, stderr))
    return nothing
end
