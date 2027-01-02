#! This file will likely end up being part of PhysiCellModelManager.jl

using LightXML

"""
    loadCustomCode(S::AbstractSampling[; force_recompile::Bool=false])

Load and compile custom code for a simulation, monad, or sampling.

The executable is named for the PhysiCell version it is built against (see `executableName`)
and lives in the custom code folder's build folder (see `buildFolder`), so its presence there
is itself the record that a build for that version finished. Nothing the decision below reads
is written before `make` succeeds, and a compilation that does not finish deletes any
executable it was replacing, so a failed compilation cannot look like a finished one on the
next run.

The PhysiCell version is re-resolved first (see `refreshPhysiCellVersion`), so a PhysiCell
that changed mid-session is compiled for and recorded as what it now is.

Recompilation is necessary when the macros required by `S` differ from those recorded by the
last successful compilation, when no executable exists for the PhysiCell version in use, or
when that version cannot be pinned down at all (see `unreproduciblePhysiCellVersion`).
If compilation is required, copy the PhysiCell directory to a temporary directory to avoid conflicts.
Then, compile the project, recording the output and error in the `custom_codes` folder used.
On success, move the compiled executable into the build folder, record the macros used, and
delete the temporary PhysiCell folder.
"""
function loadCustomCode(S::AbstractSampling; force_recompile::Bool=false)
    refreshPhysiCellVersion() #! PhysiCell may have been pulled, checked out, or edited since initialization; every decision below must be made against what is on disk now
    cflags, macros, recompile, clean = compilerFlags(S)
    recompile |= unreproduciblePhysiCellVersion() #! a dirty or downloaded PhysiCell can change without its recorded version changing, so the executable name is not a trustworthy cache key

    recompile |= force_recompile #! if force_recompile is true, then recompile no matter what

    if !recompile
        return true
    end

    rand_suffix = randstring(10) #! just to ensure that no two nodes try to compile at the same place at the same time
    temp_physicell_dir = joinpath(trialFolder(S), "temp_physicell_$(rand_suffix)")
    #! copy the entire PhysiCell directory to a temporary directory to avoid conflicts with concurrent compilation
    cp(physicellDir(), temp_physicell_dir; force=true)

    temp_custom_modules_dir = joinpath(temp_physicell_dir, "custom_modules")
    if isdir(temp_custom_modules_dir)
        rm(temp_custom_modules_dir; force=true, recursive=true)
    end
    path_to_input_custom_codes = locationPath(:custom_code, S)
    cp(joinpath(path_to_input_custom_codes, "custom_modules"), temp_custom_modules_dir; force=true)

    cp(joinpath(path_to_input_custom_codes, "main.cpp"), joinpath(temp_physicell_dir, "main.cpp"), force=true)
    cp(joinpath(path_to_input_custom_codes, "Makefile"), joinpath(temp_physicell_dir, "Makefile"), force=true)

    if clean
        cd(()->quietRun(`make clean`), temp_physicell_dir)
    end

    path_to_executable = pathToExecutable(S)
    executable_name = basename(path_to_executable) #! `make` must produce exactly the file we move into place
    path_to_compilation_log = joinpath(path_to_input_custom_codes, "compilation.log")
    path_to_compilation_err = joinpath(path_to_input_custom_codes, "compilation.err")
    cmd = Cmd(`make -j 8 CC=$(simulator().compiler) PROGRAM_NAME=$(executable_name) CFLAGS=$(cflags)`; env=ENV, dir=temp_physicell_dir) #! compile the custom code in the PhysiCell directory and return to the original directory

    println("Compiling custom code for $(S.inputs[:custom_code].folder). See $(path_to_compilation_log) for more information.")

    try
        run(pipeline(cmd; stdout=path_to_compilation_log, stderr=path_to_compilation_err))
    catch e
        println("""
        Compilation failed.
        Error: $e
        Check $(path_to_compilation_err) for more information.
        Here is the compilation.log:
        $(read(path_to_compilation_log, String))
        Here is the compilation.err:
        $(read(path_to_compilation_err, String))
        """
        )
        return abandonBuild(path_to_executable, temp_physicell_dir)
    end

    #! check if the error file is empty, if it is, delete it
    if filesize(path_to_compilation_err) == 0
        rm(path_to_compilation_err; force=true)
    else
        println("Compilation exited without error, but check $(path_to_compilation_err) for warnings.")
    end

    path_to_compiled_executable = joinpath(temp_physicell_dir, executable_name)
    if !isfile(path_to_compiled_executable)
        println("""
        Compilation exited without error, but produced no executable at $(path_to_compiled_executable).
        Check $(path_to_compilation_log) for more information.
        """
        )
        return abandonBuild(path_to_executable, temp_physicell_dir)
    end

    mkpath(buildFolder(S))
    mv(path_to_compiled_executable, path_to_executable, force=true)
    writeMacrosFile(S, macros) #! only now that an executable exists is it true that this is what was compiled
    removeLegacyBuildArtifacts(path_to_input_custom_codes)

    rm(temp_physicell_dir; force=true, recursive=true)
    return true
end

"""
    abandonBuild(path_to_executable::String, temp_physicell_dir::String)

Clean up after a compilation that did not produce a usable executable, and return `false`.

Deletes whatever executable is already sitting at `path_to_executable`. It was built for the
same PhysiCell version, but from before whatever prompted this compilation — changed macros,
a `force_recompile`, or an edited PhysiCell working tree — so it is exactly the file that
would otherwise tell the next run its build was finished.
"""
function abandonBuild(path_to_executable::String, temp_physicell_dir::String)
    rm(path_to_executable; force=true)
    rm(temp_physicell_dir; force=true, recursive=true)
    return false
end

"""
    compilerFlags(S::AbstractSampling)

Generate the compiler flags for the given sampling object `S`.

Generate the necessary compiler flags based on the system and the macros required by the sampling object `S`.
If the required macros differ from those recorded by the last successful compilation (as stored in macros.txt), then recompile and clean.
If no executable exists for the PhysiCell version in use, then recompile.

# Returns
- `cflags::String`: The compiler flags as a string.
- `macros::Vector{String}`: The macros the compilation must define, to be recorded only once it succeeds.
- `recompile::Bool`: A boolean indicating whether recompilation is needed.
- `clean::Bool`: A boolean indicating whether cleaning is needed.
"""
function compilerFlags(S::AbstractSampling)
    recompile = false #! only recompile if need is found
    clean = false #! only clean if need is found
    cflags = "-march=$(simulator().march_flag) -O3 -fomit-frame-pointer -fopenmp -m64 -std=c++11"
    if Sys.isapple()
        if strip(read(`uname -s`, String)) == "Darwin"
            cc_path = strip(read(`which $(simulator().compiler)`, String))
            var = strip(read(`file $cc_path`, String))
            add_mfpmath = split(var)[end] != "arm64"
        end
    else
        add_mfpmath = true
    end
    if add_mfpmath
        cflags *= " -mfpmath=both"
    end

    macros = neededMacros(S)

    if macros != readMacrosFile(S)
        #! the macros are part of every translation unit, so a build that used different ones must be discarded entirely
        recompile = true
        clean = true
    end

    for macro_flag in macros
        cflags *= " -D $(macro_flag)"
    end

    if "ADDON_ROADRUNNER" in macros
        librr_dir = joinpath(physicellDir(), "addons", "libRoadrunner", "roadrunner")
        cflags *= " -I $(joinpath(librr_dir, "include", "rr", "C"))"
        cflags *= " -L $(joinpath(librr_dir, "lib"))"
        cflags *= " -l roadrunner_c_api"

        prepareLibRoadRunner()
    end

    recompile = recompile || !executableExists(S.inputs[:custom_code].folder) #! last chance to recompile: do so if no executable exists for the PhysiCell version in use

    return cflags, macros, recompile, clean
end

"""
    unreproduciblePhysiCellVersion()

Whether the PhysiCell version in use cannot be pinned down by the version PCMM records for it.

`true` when the PhysiCell repository has uncommitted changes (`-dirty`) or when PhysiCell was
downloaded rather than cloned (`-download`). In both cases the source can change without the
recorded version changing, so the name of an existing executable proves nothing and the
custom code is recompiled on every run.
"""
function unreproduciblePhysiCellVersion()
    physicell_commit_hash = physiCellCommitHash()
    if endswith(physicell_commit_hash, "-dirty")
        println("PhysiCell repo is dirty. Recompiling to be safe...")
        return true
    end
    if endswith(physicell_commit_hash, "-download")
        println("PhysiCell repo is downloaded. Recompiling to be safe...")
        return true
    end
    return false
end

"""
    executableName([physicell_commit_hash::AbstractString])

Name of the compiled PhysiCell executable for a given PhysiCell version, defaulting to the version in use.

The version is part of the file name so that the file's existence is proof that a build for
that version completed; there is no separate bookkeeping file to fall out of step with it.
Windows names carry a `.exe` extension.

# Examples
```julia-repl
julia> PhysiCellModelManager.executableName("4a9ba0c1e0b4c1a8d9f70e0f6d4e6b8c1a2b3c4d")
"project_4a9ba0c1e0b4c1a8d9f70e0f6d4e6b8c1a2b3c4d"
```
"""
executableName(physicell_commit_hash::AbstractString=physiCellCommitHash()) = baseToExecutable("project_$(sanitizedForFilename(physicell_commit_hash))")

"""
    sanitizedForFilename(s::AbstractString)

Replace each character of `s` outside `[A-Za-z0-9._-]` with `_` so that `s` is safe to use in a file name.

A PhysiCell version is either a git commit hash or the first line of the `VERSION.txt`
shipped by whichever PhysiCell the user downloaded, so it is not guaranteed to be tame.
"""
sanitizedForFilename(s::AbstractString) = replace(s, r"[^A-Za-z0-9._-]" => "_")

"""
    build_folder_name

Name of the subfolder of a custom code folder that holds compiled executables.

Executables live in their own folder so that clearing them is an exact operation on a
directory PCMM owns, rather than a name match against the custom code folder, where the user
keeps `main.cpp`, `Makefile`, `custom_modules`, and anything else they please.
"""
const build_folder_name = "pcmm_build"

"""
    buildFolder(custom_code_folder::String)
    buildFolder(S::AbstractSampling)

Path to the folder holding a custom code folder's compiled executables.
"""
buildFolder(custom_code_folder::String) = joinpath(locationPath(:custom_code, custom_code_folder), build_folder_name)
buildFolder(S::AbstractSampling) = joinpath(locationPath(:custom_code, S), build_folder_name)

"""
    pathToExecutable(custom_code_folder::String)
    pathToExecutable(S::AbstractSampling)

Path to the executable for the PhysiCell version in use, inside a custom code folder's build folder.
"""
pathToExecutable(custom_code_folder::String) = joinpath(buildFolder(custom_code_folder), executableName())
pathToExecutable(S::AbstractSampling) = joinpath(buildFolder(S), executableName())

"""
    executableExists(custom_code_folder::String)

Check if the custom code folder holds an executable built against the PhysiCell version in use.
"""
executableExists(custom_code_folder::String) = isfile(pathToExecutable(custom_code_folder))

"""
    isCompilationArtifact(filename::AbstractString)

Whether `filename`, a bare file name at the top level of a custom code folder, is a file PCMM writes while compiling and may therefore delete.

Every name is matched exactly, so nothing the user keeps in the folder can be taken for a
build artifact. Executables are not in this list at all — they live in the build folder (see
`buildFolder`) — and the rest are `legacy_artifact_names`.
"""
isCompilationArtifact(filename::AbstractString) = filename in ("compilation.log", "compilation.err", "macros.txt") || filename in legacy_artifact_names

"""
    legacy_artifact_names

Top-level names PCMM v0.3.3 and earlier wrote into a custom code folder and no longer reads.

That version named every executable `project` and tracked the PhysiCell version in
`physicell_commit_hash.txt`. Both spellings of the executable are listed so that a data
folder built on another platform is cleaned too.
"""
const legacy_artifact_names = ("project", "project.exe", "physicell_commit_hash.txt")

"""
    removeLegacyBuildArtifacts(path_to_custom_codes_folder::String)

Delete the build bookkeeping of PCMM v0.3.3 and earlier from a custom code folder.

Leaving that pair in place is how a project keeps looking like it has a build it does not
have, so it goes once a build under the current naming has succeeded.
"""
function removeLegacyBuildArtifacts(path_to_custom_codes_folder::String)
    for filename in legacy_artifact_names
        path_to_file = joinpath(path_to_custom_codes_folder, filename)
        if isfile(path_to_file)
            rm_hpc_safe(path_to_file; force=true)
        end
    end
    return nothing
end

"""
    neededMacros(S::AbstractSampling)

The macros the custom code for the sampling object `S` must be compiled with.

Starts from the macros recorded by the last successful compilation (macros.txt) and appends
any that `S` newly requires, preserving the recorded order so the result can be compared
against the file to decide whether a recompilation is needed. Every check runs, so a
sampling needing more than one new macro gets all of them in one compilation.
"""
function neededMacros(S::AbstractSampling)
    macros = readMacrosFile(S)
    if !("ADDON_PHYSIECM" in macros) && isPhysiECMNeeded(S)
        push!(macros, "ADDON_PHYSIECM")
    end
    if !("ADDON_ROADRUNNER" in macros) && isRoadRunnerNeeded(S)
        push!(macros, "ADDON_ROADRUNNER")
    end

    #! check others...

    return macros
end

"""
    isPhysiECMNeeded(S::AbstractSampling)

Check if the PhysiECM macro is needed for the sampling object `S`.

The macro is needed if either 1) the `inputs` includes `ic_ecm` or 2) the configuration file has `ecm_setup` enabled.
"""
function isPhysiECMNeeded(S::AbstractSampling)
    if S.inputs[:ic_ecm].id != -1
        #! if this sampling is providing an ic file for ecm, then we need the macro
        return true
    end
    #! check if ecm_setup element has enabled="true" in config files
    prepareVariedInputFolder(:config, S)
    return isPhysiECMInConfig(S)
end

"""
    isPhysiECMInConfig(S::AbstractSampling)

Check if any of the simulations in `S` have a configuration file with `ecm_setup` enabled.
"""
function isPhysiECMInConfig(M::AbstractMonad)
    path_to_xml = joinpath(locationPath(:config, M), locationVariationsFolder(:config), "config_variation_$(M.variation_id[:config]).xml")
    xml_doc = parse_file(path_to_xml)
    xml_path = ["microenvironment_setup", "ecm_setup"]
    ecm_setup_element = retrieveElement(xml_doc, xml_path; required=false)
    physi_ecm_in_config = !isnothing(ecm_setup_element) && attribute(ecm_setup_element, "enabled") == "true" #! note: attribute returns nothing if the attribute does not exist
    free(xml_doc)
    return physi_ecm_in_config
end

function isPhysiECMInConfig(sampling::Sampling)
    #! otherwise, no previous sampling saying to use the macro, no ic file for ecm, and the base config file does not have ecm enabled,
    #! now just check that the variation is not enabling the ecm
    for monad in Monad.(constituentIDs(sampling))
        if isPhysiECMInConfig(monad)
            return true
        end
    end
    return false
end

"""
    isRoadRunnerNeeded(S::AbstractSampling)

Check if the RoadRunner macro is needed for the sampling object `S`.

The macro is needed if either 1) the `inputs` defines an `intracellular` file with `roadrunner` intracellulars or 2) the configuration file has `roadrunner` intracellulars defined.
"""
function isRoadRunnerNeeded(S::AbstractSampling)
    prepareVariedInputFolder(:config, S)
    return isRoadRunnerInInputs(S) || isRoadRunnerInConfig(S)
end

"""
    isRoadRunnerInInputs(S::AbstractSampling)

Check if the `inputs` for the sampling object `S` defines an `intracellular` file with `roadrunner` intracellulars.
"""
function isRoadRunnerInInputs(S::AbstractSampling)
    if S.inputs[:intracellular].id == -1
        return false
    end
    path_to_xml = joinpath(locationPath(:intracellular, S), S.inputs[:intracellular].basename)
    xml_doc = parse_file(path_to_xml)
    is_nothing = retrieveElement(xml_doc, ["intracellulars"; "intracellular:type:roadrunner"]) |> isnothing
    free(xml_doc)
    return !is_nothing
end

"""
    isRoadRunnerInConfig(S::AbstractSampling)

Check if any of the simulations in `S` have a configuration file with `roadrunner` intracellulars defined.
"""
function isRoadRunnerInConfig(S::AbstractSampling)
    path_to_xml = joinpath(locationPath(:config, S), "PhysiCell_settings.xml")
    xml_doc = parse_file(path_to_xml)
    cell_definitions_element = retrieveElement(xml_doc, ["cell_definitions"])
    ret_val = false
    for child in child_elements(cell_definitions_element)
        phenotype_element = find_element(child, "phenotype")
        intracellular_element = find_element(phenotype_element, "intracellular")
        if isnothing(intracellular_element)
            continue
        end
        if attribute(intracellular_element, "type") == "roadrunner"
            ret_val = true
            break
        end
    end
    free(xml_doc)
    return ret_val
end

"""
    prepareLibRoadRunner()

Prepare the libRoadRunner library for use with PhysiCell.
"""
function prepareLibRoadRunner()
    #! this is how PhysiCell handles downloading libRoadrunner
    println("preparing libRoadrunner library for use with PhysiCell...")
    librr_base_dir = joinpath(physicellDir(), "addons", "libRoadrunner")
    librr_dir = joinpath(librr_base_dir, "roadrunner")
    librr_file = joinpath(librr_dir, "include", "rr", "C", "rrc_api.h")
    if !isfile(librr_file)
        python = Sys.iswindows() ? "python" : "python3"
        cmd = `$(python) $(joinpath(".", "beta", "setup_libroadrunner.py"))`
        cd(() -> quietRun(cmd), physicellDir())
        @assert isfile(librr_file) "libRoadrunner was not downloaded properly."

        #! remove the downloaded binary (I would think the script would handle this, but it does not)
        files = readdir(librr_base_dir; join=true, sort=false)
        for path_to_file in files
            if isfile(path_to_file) &&
                (
                    endswith(path_to_file, "roadrunner_macos_arm64.tar.gz") ||
                    endswith(path_to_file, "roadrunner-osx-10.9-cp36m.tar.gz") ||
                    endswith(path_to_file, "roadrunner-win64-vs14-cp35m.zip") ||
                    endswith(path_to_file, "cpplibroadrunner-1.3.0-linux_x86_64.tar.gz") ||
                    endswith(path_to_file, "roadrunner_manylinux.zip") ||
                    endswith(path_to_file, "roadrunner_macos_arm64.zip")
                )
                #! remove the downloaded binary
                rm(path_to_file; force=true)
            end
        end
    end

    if Sys.iswindows()
        return
    end

    env_var = Sys.isapple() ? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH"
    env_file = (haskey(ENV, "SHELL") && contains(ENV["SHELL"], "zsh")) ? ".zshenv" : ".bashrc"
    path_to_env_file = "~/$(env_file)"
    librr_lib_path = joinpath(librr_dir, "lib")

    if !haskey(ENV, env_var) || !libRoadRunnerOnPath(ENV[env_var], librr_lib_path)
        println("""
        Warning: Shell environment variable $(env_var) either not found or does not include the path to an installation of libRoadrunner.
        For now, we will add this path to your ENV variable in this Julia session.
        Run this command in your terminal to add it to your $(env_file) as a relative path and this should be resolved permanently:

            $(_libRoadRunnerShellCommand(env_var, path_to_env_file))

        """)
        existing_paths = get(ENV, env_var, "")
        separator = isempty(existing_paths) ? "" : ":" #! an empty entry would mean the working directory; at this point, we know this is not a Windows system
        ENV[env_var] = existing_paths * separator * "./addons/libRoadrunner/roadrunner/lib"
    end
end

"""
    _libRoadRunnerShellCommand(env_var::AbstractString, path_to_env_file::AbstractString)

The shell command that appends a line to the shell startup file adding the libRoadRunner library to `env_var`, keeping the paths already in it.
"""
function _libRoadRunnerShellCommand(env_var::AbstractString, path_to_env_file::AbstractString)
    #! single quotes: the variable must reach the file unexpanded, so that each new shell expands it
    #! leading \n: the file may not end in a newline. \${VAR:+\$VAR:}: existing paths and a colon, or nothing if there are none
    return """printf '\\nexport $(env_var)="\${$(env_var):+\$$(env_var):}./addons/libRoadrunner/roadrunner/lib"\\n' >> $(path_to_env_file)"""
end

"""
    libRoadRunnerOnPath(env_var::String, librr_lib_path::String; working_dir::String=physicellDir())

Check if the libRoadRunner library path is included in the environment variable.

The `librr_lib_path` must be an absolute path, and the function will resolve relative paths based on the `working_dir`.
Returns `true` if the path is found, otherwise `false`.
"""
function libRoadRunnerOnPath(env_var::String, librr_lib_path::String; working_dir::String=physicellDir())
    normalized_librr_lib_path = normpath(librr_lib_path)
    @assert isabspath(normalized_librr_lib_path) "The path to the libRoadRunner library must be absolute. Provided: $(normalized_librr_lib_path)"
    os_variable_separator = Sys.iswindows() ? ";" : ":"
    paths = split(env_var, os_variable_separator)
    for path in paths
        resolved_path = isabspath(path) ? path : joinpath(working_dir, path)
        if normpath(resolved_path) == normalized_librr_lib_path
            return true
        end
    end

    return false
end

"""
    pathToMacrosFile(S::AbstractSampling)

Path to the file recording the macros the custom code for the sampling object `S` was last compiled with.
"""
pathToMacrosFile(S::AbstractSampling) = joinpath(locationPath(:custom_code, S), "macros.txt")

"""
    readMacrosFile(S::AbstractSampling)

Read the macros recorded by the last successful compilation for the sampling object `S` into a vector of strings, one macro per entry.
"""
function readMacrosFile(S::AbstractSampling)
    path_to_macros = pathToMacrosFile(S)
    if !isfile(path_to_macros)
        return String[]
    end
    return readlines(path_to_macros)
end

"""
    writeMacrosFile(S::AbstractSampling, macros::Vector{String})

Record `macros` as the macros the custom code for the sampling object `S` was compiled with.

Called only after a compilation succeeds. Written any earlier, a failed compilation would
leave the file claiming macros no executable was ever built with, and the next run would skip
the `make clean` that a macro change requires.
"""
function writeMacrosFile(S::AbstractSampling, macros::Vector{String})
    open(pathToMacrosFile(S), "w") do f
        for macro_name in macros
            println(f, macro_name)
        end
    end
    return nothing
end

"""
    setMarchFlag(flag::String)

Set the march flag to `flag`. Used for compiling the PhysiCell code.
"""
function setMarchFlag(flag::String)
    simulator().march_flag = flag
end

"""
    baseToExecutable(s::String)

Convert a string to an executable name based on the operating system.
If the operating system is Windows, append ".exe" to the string.
"""
function baseToExecutable end
if Sys.iswindows()
    baseToExecutable(s::String) = "$(s).exe"
else
    baseToExecutable(s::String) = s
end
