using Documenter, BonitoFiles

# The screenshots are taken now, with a headless browser: they live only in the
# built site, which CI publishes (the README shows them from there).
include("screenshots.jl")
on_ci = get(ENV, "CI", "false") == "true"
screenshots(joinpath(@__DIR__, "src", "assets", "screenshots");
            root = on_ci ? joinpath(homedir(), "Files") : joinpath(mktempdir(), "Files"))

makedocs(;
    sitename = "BonitoFiles.jl",
    modules = [BonitoFiles],
    repo = Remotes.GitHub("SimonDanisch", "BonitoFiles.jl"),
    format = Documenter.HTML(; prettyurls = on_ci, edit_link = "main"),
    pages = ["Home" => "index.md",
             "Using it" => "usage.md",
             "Keyboard and mouse" => "shortcuts.md",
             "API" => "api.md"],
    checkdocs = :exports,
)

deploydocs(; repo = "github.com/SimonDanisch/BonitoFiles.jl.git", devbranch = "main", push_preview = true)
