using LightXML, PhysiCellXMLRules

filename = @__FILE__
filename = split(filename, "/") |> last
str = "TESTING WITH $(filename)"
hashBorderPrint(str)

export_test(folder) = begin
    @test isdir(folder)
    @test isfile(joinpath(folder, "config", "PhysiCell_settings.xml"))
    @test isfile(joinpath(folder, "main.cpp"))
    @test isfile(joinpath(folder, "Makefile"))
    @test isfile(joinpath(folder, "custom_modules", "custom.cpp"))

    @test begin
        lines = readlines(joinpath(folder, "main.cpp"))
        return !any(contains.(lines, "argument_parser"))
    end

    @test begin
        lines = readlines(joinpath(folder, "custom_modules", "custom.cpp"))
        return !any(contains.(lines, "load_initial_cells"))
    end
end

export_folder = exportSimulation(1)
export_test(export_folder)

ic_cell_xml_folder = exportSimulation(simulation_with_ic_cell_xml_id)
export_test(ic_cell_xml_folder)

# make sim with ic substrate
config = "0_template"
custom_code = "0_template"
ic_substrate = "0_template"
inputs = InputFolders(config, custom_code; ic_substrate=ic_substrate)
dv = DiscreteVariation(["overall", "max_time"], 12)
out = run(inputs, dv)
@test out.trial isa Simulation
export_folder = exportSimulation(PhysiCellModelManager.trialID(out))
export_test(export_folder)

# make sim with ic ecm
config = "template-ecm"
custom_code = "template-ecm"
ic_ecm = "template-ecm"
inputs = InputFolders(config, custom_code; ic_ecm=ic_ecm)
dv = DiscreteVariation(["overall", "max_time"], 12)
out = run(inputs, dv)
@test out.trial isa Simulation
export_folder = exportSimulation(PhysiCellModelManager.trialID(out))
export_test(export_folder)

# make sim with id dc
config = "dirichlet_from_file"
custom_code = "dirichlet_from_file"
ic_dc = "dirichlet_from_file"
inputs = InputFolders(config, custom_code; ic_dc=ic_dc)
dv = DiscreteVariation(["overall", "max_time"], 12)
out = run(inputs, dv)
@test out.trial isa Simulation
export_folder = exportSimulation(PhysiCellModelManager.trialID(out))
export_test(export_folder)

# export with intracellulars
simulation_id = pcmm_output_intracellular |> simulationIDs |> first
path_to_exported_folder = exportSimulation(simulation_id, "IntracellularTestExport")
path_to_xml = joinpath(path_to_exported_folder, "config", "PhysiCell_settings.xml")
@test isfile(path_to_xml)
xml_doc = parse_file(path_to_xml)
path_to_intracellular = ["cell_definitions", "cell_definition:name:default", "phenotype", "intracellular"]
intracellular_element = PhysiCellModelManager.retrieveElement(xml_doc, path_to_intracellular)
@test attribute(intracellular_element, "type") == "roadrunner"
sbml_filename_element = find_element(intracellular_element, "sbml_filename")
@test !isnothing(sbml_filename_element)
filename = content(sbml_filename_element)
@test isfile(joinpath(path_to_exported_folder, filename))

# test failure mode of ruleset export
invalid_ruleset_folder = joinpath(PhysiCellModelManager.dataDir(), "inputs", "rulesets_collections", "invalid_ruleset")
mkdir(invalid_ruleset_folder)
path_to_csv = joinpath(invalid_ruleset_folder, "temp.csv")
write(path_to_csv, "default,contact with default,increases,persistence time,100.0,0.5,8,0")
path_to_xml = joinpath(invalid_ruleset_folder, "base_rulesets.xml")
writeRules(path_to_xml, readRules(path_to_csv))
xml_doc = parse_file(path_to_xml)
signal = PhysiCellModelManager.retrieveElement(xml_doc, ["behavior_ruleset:name:default", "behavior:name:persistence time", "increasing_signals", "signal:name:contact with default"])
set_attribute(signal, "type", "invalid_type")
save_file(xml_doc, path_to_xml)
free(xml_doc)
PhysiCellModelManager.ModelManager.reinitializeDatabase()

inputs = InputFolders("0_template", "0_template"; rulesets_collection=basename(invalid_ruleset_folder))
sim = Simulation(inputs)

path_to_exported_folder = exportSimulation(sim, "InvalidRulesetExport")
@test isfile(joinpath(path_to_exported_folder, "config", "cell_rules.xml"))

deleteSimulation(sim.id)

# exporting into a folder that already holds other files keeps them
export_folder = joinpath(mktempdir(), "ExistingFolder")
path_to_notes = joinpath(export_folder, "config", "notes.txt")
mkpath(dirname(path_to_notes))
write(path_to_notes, "keep me")
exportSimulation(1, export_folder)
export_test(export_folder)
@test read(path_to_notes, String) == "keep me"

# exporting over an earlier export throws and changes nothing
path_to_main = joinpath(export_folder, "main.cpp")
write(path_to_main, "my edits")
@test_throws ArgumentError exportSimulation(1, export_folder)
@test read(path_to_main, String) == "my edits"
@test read(path_to_notes, String) == "keep me"

# a failed export leaves the target folder as it was
bad_main_folder = joinpath(PhysiCellModelManager.dataDir(), "inputs", "custom_codes", "unexportable_main")
cp(joinpath(PhysiCellModelManager.dataDir(), "inputs", "custom_codes", "0_template"), bad_main_folder)
write(joinpath(bad_main_folder, "main.cpp"), "int main() { return 0; }\n") # revertMain cannot find the argument parser
PhysiCellModelManager.ModelManager.reinitializeDatabase()
sim = Simulation(InputFolders("0_template", "unexportable_main"))

export_folder = joinpath(mktempdir(), "ExistingFolder")
path_to_notes = joinpath(export_folder, "notes.txt")
mkpath(export_folder)
write(path_to_notes, "keep me")
@test exportSimulation(sim, export_folder) == export_folder
@test readdir(export_folder) == ["notes.txt"]
@test read(path_to_notes, String) == "keep me"

# an export that throws partway also leaves the target folder as it was
cp(joinpath(PhysiCellModelManager.dataDir(), "inputs", "custom_codes", "0_template", "main.cpp"), joinpath(bad_main_folder, "main.cpp"); force=true)
write(joinpath(bad_main_folder, "custom_modules", "custom.cpp"), "") # revertCustomCPP cannot find load_initial_cells
@test_throws Exception exportSimulation(sim, export_folder)
@test readdir(export_folder) == ["notes.txt"]

# a failed export to a new folder does not create it
new_folder = joinpath(mktempdir(), "NewFolder")
@test_throws Exception exportSimulation(sim, new_folder)
@test !ispath(new_folder)

deleteSimulation(sim.id)
