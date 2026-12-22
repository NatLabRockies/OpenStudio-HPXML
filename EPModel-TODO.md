# EPModel Compatibility TODOs

Objective: run OpenStudio-HPXML on the OpenStudio 4.0 EPModel API with simulation results equivalent to the OpenStudio 3.12 workflow, without breaking the 3.12 workflow.

- `Version::UseEPModel` selects the temporary OpenStudio 4.0 EPModel path when `OpenStudio::EPModel` is present; when false, retain the OpenStudio 3.12 workflow.
- A shim is Ruby compatibility code in `resources/epmodel.rb` that lets existing resource code work around an EPModel API gap using available EPModel APIs. For example, `Surface#setSurfacePropertyOtherSideCoefficients` writes the coefficients pointer and boundary-condition field.
- Keep shims in `resources/epmodel.rb` and preserve existing resource calls whenever possible. When EPModel lacks a constructor, provide a compatible class-level `.new` implementation under the expected namespace; if the returned object needs downstream behavior EPModel also lacks, override that method there as well.
- `resources/epmodel.rb` is organized into sections: shared helpers and process-local state; geometry; internal loads and zones; schedules, calendar, site, and workflow; HVAC; plant loops and water heating; EMS and output objects; model-level getters, cloning, and `Model#addObjects`; and direct IDF export normalization. Add a shim to its section, and any handle-keyed state to the state block at the top. For simple field accessors, use the shared helpers instead of writing each method: `define_pointer_setters` and `define_target_getters` (object reference fields), `push_extensible_group`, and `expose_classes` (compatibility classes under `OpenStudio::Model`).
- Do not add a resource-level `Version::UseEPModel` switch merely to work around a missing API. Use resource-level switches only when EPModel requires a genuinely different algorithm or call sequence.
- Record each EPModel API gap and its current workaround in the relevant section of this TODO. After any change to the EPModel API Calls table (adding rows, or changing an **EPModel Status** value), rerun the recount command under that heading and update the coverage counts. After adding or removing rows, also run the renumber command there.
- `resources/epmodel.rb` is excluded from the `Style/Documentation` and `Style/DocumentationMethod` RuboCop cops and from `workflow/tests/test_docs.rb`; document shims in this TODO instead of YARD comments.
- EPModel `ModelObject#name` returns a `String`, while OpenStudio 3.12 returns an `OptionalString`. In resource code, use `name.to_s` (works for both) instead of `name.get`; string interpolation (`"#{object.name}"`) also works for both.

## Baseline Checks

```bash
../OS-build-release/Products/openstudio.exe workflow/run_simulation.rb -x workflow/sample_files/base.xml -d -o 1
../OS-build-release-dev-4/Products/openstudio.exe workflow/run_simulation.rb -x workflow/sample_files/base.xml -d -o 2
```

Compare the EnergyPlus error files from both runs; a successful simulation alone is not sufficient validation:

```bash
diff -u 1/run/eplusout.err 2/run/eplusout.err
```

Review warning, severe, and fatal message differences. Do not require byte-for-byte equality because the OpenStudio builds may use different EnergyPlus versions.

## Base Sample Sweep

Run `workflow/sample_files/base*.xml` in filename order with both builds, using output folder `1` for OpenStudio 3.12 and `2` for EPModel. Compare each pair's `eplusout.err` files. Stop at an EPModel API gap or an unexpected warning, severe error, or fatal error difference, and rerun that sample after addressing the issue.

Expected EnergyPlus warning differences that do not stop the sweep:

- **EPModel only:** Fixed minimum airflow is ignored on VAV terminals.
- **Legacy only, shared ground-loop and ground-source desuperheater samples:** Water-to-air heat pump coil airflow is below 25% of rated airflow. EnergyPlus 26.2 adjusts airflow for cycling-fan runtime before checking the threshold; the warning also disappears when the transitioned legacy IDFs are run on 26.2.
- **EnergyPlus 26.2 only, ground-source desuperheater sample:** Low-temperature viscosity warning for 20% propylene glycol. The loop goes below the 0°C property-table limit in both versions, but 25.2 reverses the high- and low-temperature viscosity warning checks. The transitioned legacy IDF produces the same 152 viscosity warning occurrences on 26.2.

## Observed EPModel Messages

Successful EPModel base runs emit these nonfatal OpenStudio messages:

- A `ZoneHVAC:EquipmentConnections` object has no name, and automatic naming fails. Its origin and impact remain unexplained.
- Plant-side and demand-side branch lists have one branch; EPModel treats it as the equipment branch and adds inlet/outlet branches.
- PlantLoop connector port counts differ from the branch lists; EPModel rebuilds the ports from branch order.

The `ZoneHVAC:EquipmentConnections`, one-branch BranchList, and connector port count messages are ignored by the run.log check in `workflow/tests/util.rb` when `Version::UseEPModel` is true. Remove those exceptions as the underlying causes are fixed.

OSW runs (`openstudio run -w`) also log two OpenStudio 4.0 workflow messages, because the weather file is set by the `HPXMLtoOpenStudio` measure rather than the OSW or seed model (see `OSRunner#setLastEpwFilePath`):

- Two `'UseWeatherFile' is selected in YearDescription, but there are no weather file set for the model.` errors at workflow initialization.
- `EPW file not found` at translation; the measure has already staged `in.epw` in the run directory, so EnergyPlus still finds it.

`test_template_osws` in `workflow/tests/test_other.rb` ignores these and the EPModel messages above when `Version::UseEPModel` is true. It and `test_run_simulation_output_formats` check for `in.idf` instead of the debug `in.osm` (see Debug Output).

## Direct IDF Export Normalization

`EPModelCompatibility.normalize_workspace` in `resources/epmodel.rb` compensates for behavior normally provided by the legacy ForwardTranslator. For example, OpenStudio surfaces use the type `RoofCeiling`, which EnergyPlus rejects; whether it becomes `Roof` or `Ceiling` depends on the outside boundary condition, which can change after the type is set (e.g., `createAdjacentSurface` during unit merging). OpenStudio 3.12 makes that choice during forward translation; under EPModel, the `Surface#setSurfaceType` shim stores a provisional `Roof` and `normalize_workspace` makes the final choice. The OpenStudio 4.0 workflow (`openstudio run -w`) serializes the post-measure EPModel directly as the EnergyPlus workspace, so `HPXMLtoOpenStudio/measure.rb` applies it to the model in place at the end of the measure. `run_simulation.rb` (`meta_measure.rb`) applies it again to its exported workspace after the reporting measures' output requests, so each step is idempotent:

- Adds `GlobalGeometryRules` with the legacy defaults when the object is missing.
- Adds `Output:SQLite` (`SimpleAndTabular`) when `OutputControl:Files` requests SQLite output; otherwise EnergyPlus writes an empty `eplusout.sql`.
- Adds `Output:Table:SummaryReports` (`AllSummary`) and `OutputControl:Table:Style` (`HTML`) when missing, matching the legacy ForwardTranslator defaults that tests query from `eplusout.sql`.
- Maps `RoofCeiling`, and EPModel `Roof`/`Ceiling`, to EnergyPlus `Roof` or `Ceiling` based on envelope boundary conditions, matching the legacy ForwardTranslator.
- Fills empty `PlantEquipmentOperationSchemes` with an uncontrolled scheme for vertical ground heat exchangers using the corresponding `GroundHeatExchanger:System` objects, matching the legacy ForwardTranslator; it also adds a default heating-load scheme for heating supply components.
- Adds adiabatic pipes to empty demand-side endpoint branches to match the PlantLoop inlet and outlet nodes. Other cooling and uncontrolled schemes are not synthesized: EPModel `HVACComponent#componentType` currently reports `Heating` for some cooling equipment, so it is not a reliable general classifier.
- Sets blank load distribution schemes to `Optimal` on boiler loops serving water baseboards or heating coils. Preserves explicit schemes and leaves dedicated DHW loops unchanged.
- Synchronizes a preheat tank's (desuperheater or solar storage tank) use-side outlet with its plant branch after the main tank is inserted downstream.
- Replaces a wrapped heat-pump water heater's tank reference with the wrapper in plant branches and equipment lists, preserving the tank's plant node connections, and points the wrapper's tank use-side nodes at the tank's current use-side nodes (they don't follow the tank when it's moved downstream of a solar storage tank).
- Adds an `OutdoorAir:NodeList` entry (`<name> Ambient Temp OA Node`) for each `WaterHeater:Mixed` whose ambient temperature indicator is `Outdoors` and has no outdoor air node, matching the legacy ForwardTranslator; EnergyPlus requires the node.
- Reorders `ElectricLoadCenter:Distribution` objects by name, as the legacy ForwardTranslator writes each object type sorted by name; EPModel writes them in creation order. EnergyPlus dispatches load centers in input order, so a battery tracking facility demand on the PV load center otherwise runs before the generator load centers (`base-pv-generators-battery.xml` battery end use and resilience).

`run_simulation.rb` also removes unreferenced `Schedule:Constant` objects from its exported workspace (`remove_unused_schedule_constants`, called from `meta_measure.rb`), keeping names referenced by EMS sensors and actuators; its 3.12 branch similarly removes unused always-on/off schedules. The OSW path doesn't.

## Debug Output

With `-d`, `Outputs.write_debug_files` in `resources/output.rb` writes `in.osm` only when `Version::UseEPModel` is false. Under EPModel, `model.to_s` produces EnergyPlus IDF text rather than an OSM, so it is not written; use `in.idf` instead.

That text is not identical to `in.idf`. It is a snapshot at the end of `HPXMLtoOpenStudio`, so `in.idf` additionally reflects `ReportSimulationOutput` output requests (the direct IDF export normalization above is already applied to the snapshot). For `base.xml`, `in.idf` also omits 3 objects present in the EPModel snapshot:

- Two unnamed always-on `Schedule:Constant` objects (`Schedule Constant 1`/`2`, `OnOff` limits), apparently unreferenced.
- The air loop's `Sizing:System`. Remaining work: confirm what drops it and whether that matters when autosizing; OpenStudio 3.x writes one per air loop.

## Recurring Terms

These concepts come up in many shims below; table rows link here instead of repeating the explanation.

- **Unit merging:** `merge_unit_models` combines unit models (whole SFA/MF building runs and the unit-multiplier `-10x` simulation tests). It renames each unit's objects with `prefix_object_names`, then copies them into one model with `Model#addObjects`, which gives the copies new handles.
- **Virtual space transformation:** EPModel spaces have no transformation (origin), so the shims keep a transformation per space handle with the vertices relative to it, as in OpenStudio 3.x. `Model.intersectSurfaces`/`matchSurfaces` work in building coordinates, and `Model#toIdfFile` applies the transformations to the vertices first, as the legacy ForwardTranslator does.
- **Rename tracking:** some EPModel references are plain-text names (not object references), so they don't follow renames as OpenStudio 3.12's references do. The shim that writes such a name records the referenced object's handle, and the `Model#addObjects` shim refreshes the name from that object before copying (after `prefix_object_names`). Tracked: EMS actuator components, EMS trend variable objects, EMS output variable programs, and `OutdoorAir:NodeList` entries for fan coil outdoor air mixers and outdoor air system outboard nodes.

## EPModel API Calls

**Coverage** of the 937 API methods in the table:

- **Yes** (native, works as-is): 703 (75.0%)
- `Native` (native, needs a workaround): 75 (8.0%)
- blank (not native): 159 (17.0%)
- Native in total (**Yes** or `Native`): 778 (83.0%)

Recount after editing the table:

```bash
awk -F'|' '/^\| [0-9]+ \|/ { n++; if ($3 ~ /Yes/) y++; else if ($3 ~ /Native/) p++ } END { printf "Yes: %d (%.1f%%); Native: %d (%.1f%%); blank: %d (%.1f%%); native in total: %d (%.1f%%); of %d\n", y, 100 * y / n, p, 100 * p / n, n - y - p, 100 * (n - y - p) / n, y + p, 100 * (y + p) / n, n }' EPModel-TODO.md
```

Renumber the **#** column after adding or removing rows (rows stay in alphabetical order, so numbers after the change shift):

```bash
awk 'BEGIN { OFS = "" } /^\| [0-9]+ \|/ { sub(/^\| [0-9]+ \|/, "| " ++n " |") } { print }' EPModel-TODO.md > EPModel-TODO.tmp && mv EPModel-TODO.tmp EPModel-TODO.md
```

OpenStudio Model API calls made by resource code (outside `resources/epmodel.rb`). Every call made during a full `workflow/sample_files/base.xml` run under EPModel is listed (traced with a Ruby `TracePoint`); calls made only by other samples are listed where they needed a shim or workaround, so working native calls specific to other samples may be missing.
**EPModel Status** is one of:
- **Yes**: EPModel provides the listed method or overload, and the observed use needs no shim or workaround. A native call used by another method's shim can still work as-is.
- `Native`: EPModel provides the method or overload, but the observed use needs a shim or workaround, or has not been verified without one. The note must say what the EPModel gap is (how the native call differs from OpenStudio 3.12), not only what the shim does.
- blank: EPModel doesn't provide the method or overload, including calls used only by the OpenStudio 3.12 branch, such as `WeatherFile.setWeatherFile`.
**Remaining Work / Current Handling** records the workaround in place; a workaround does not resolve the underlying SDK gap, so keep the remaining work visible alongside it.
This is an observed-call list, not a complete EPModel API inventory. Ruby core methods, comparison operators, and constructors' internal `initialize` calls are omitted; casts are listed once per target class as `ModelObject#to_<Class>`, and per-class `additionalProperties` calls fall under `ModelObject#additionalProperties`. Calls made only by the OpenStudio 3.12 branch of a resource-level `Version::UseEPModel` switch are listed too, so each switch's gap stays visible.

| # | EPModel Status | API Method Called | File location | Remaining Work / Current Handling |
| --- | --- | --- | --- | --- |
| 1 |  | `AdditionalProperties#getFeatureAsBoolean` | `resources/epmodel.rb`, `resources/output.rb`, `ReportSimulationOutput/measure.rb` | Process-local metadata adapter. |
| 2 |  | `AdditionalProperties#getFeatureAsDouble` | `resources/epmodel.rb` | Process-local metadata adapter. |
| 3 |  | `AdditionalProperties#getFeatureAsInteger` | `resources/epmodel.rb` | Process-local metadata adapter. |
| 4 |  | `AdditionalProperties#getFeatureAsString` | `resources/epmodel.rb` | Process-local metadata adapter. |
| 5 |  | `AdditionalProperties#setFeature` | `resources/epmodel.rb` | Process-local, handle-keyed metadata; not serialized. The `clone`, `Space#clone`, `splitSurfaceForSubSurfaces`, and `Model#addObjects` shims copy features to the new handles. |
| 6 | `Native` | `AirLoopHVAC#addBranchForZone(zone, terminal)` | `resources/epmodel.rb` | Native EPModel branch operation delegated to by the legacy-name shim. EPModel removes any `ZoneHVACIdealLoadsAirSystem` from the zone (its port of OpenStudio 3.x clearing the legacy `ThermalZone` `useIdealAirLoads` flag), dropping the ideal air system that serves the unconditioned load fraction (e.g., `base-hvac-room-ac-only-partial-conditioning.xml` cooling unmet hours). Shim detaches those systems before the native call, then re-adds them and restores their cooling/heating priorities and sequential fraction schedules. |
| 7 | **Yes** | `AirLoopHVAC#demandInletNode` | `resources/airflow.rb` |  |
| 8 |  | `AirLoopHVAC#multiAddBranchForZone(zone, terminal)` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to EPModel's `addBranchForZone(zone, terminal)`, matching the legacy overload's zone/terminal branch attachment. |
| 9 | **Yes** | `AirLoopHVAC#name` | `resources/airflow.rb` |  |
| 10 | **Yes** | `AirLoopHVAC#setAvailabilitySchedule` | `resources/hvac.rb` |  |
| 11 | **Yes** | `AirLoopHVAC#setDesignSupplyAirFlowRate` | `resources/hvac.rb` |  |
| 12 | **Yes** | `AirLoopHVAC#setName` | `resources/hvac.rb` |  |
| 13 | **Yes** | `AirLoopHVAC#supplyComponents` | `resources/airflow.rb` |  |
| 14 | **Yes** | `AirLoopHVAC#supplyFan` | `resources/airflow.rb` |  |
| 15 | **Yes** | `AirLoopHVAC#supplyInletNode` | `resources/hvac.rb` |  |
| 16 | **Yes** | `AirLoopHVAC#zoneMixer` | `resources/hvac.rb` |  |
| 17 | **Yes** | `AirLoopHVAC#zoneSplitter` | `resources/hvac.rb` |  |
| 18 | `Native` | `AirLoopHVAC.new(model)` | `resources/hvac.rb`, `resources/model.rb`, `resources/epmodel.rb` | EPModel constructors create an unnamed `Schedule:Constant` as the availability schedule, orphaned once a real schedule is set (some other setters, e.g. the water heater ones, do clean up their replaced defaults). Constructor shim defaults to `alwaysOnDiscreteSchedule` as 3.12 does and removes the placeholder, so in-model `ScheduleConstant` counts match 3.12 (`tests/test_schedules.rb`). |
| 19 | `Native` | `AirLoopHVACOutdoorAirSystem.new(model, controller)` | `resources/hvac.rb`, `resources/epmodel.rb` | Native constructor takes only the model and creates a default `ControllerOutdoorAir`; shim sets the given controller and removes the orphaned default, which EnergyPlus rejects without nodes. EPModel also declares the outboard OA node in an `OutdoorAir:NodeList`, which needs [rename tracking](#recurring-terms); otherwise EnergyPlus warns that the `Controller:OutdoorAir` actuator node is not an outdoor air node (e.g., evaporative cooler `-10x` runs). |
| 20 | **Yes** | `AirLoopHVACUnitarySystem#addToNode` | `resources/hvac.rb` |  |
| 21 |  | `AirLoopHVACUnitarySystem#designSpecificationMultispeedObject` | tests, `resources/epmodel.rb` | Used by unit tests. Shim finds the `UnitarySystemPerformance:Multispeed` written by the setter shim and returns it as the `UnitarySystemPerformanceMultispeed` façade, whose `supplyAirflowRatioFields` report `heatingRatio`/`coolingRatio` as `OptionalDouble`s (empty for `Autosize`). |
| 22 | **Yes** | `AirLoopHVACUnitarySystem#setAvailabilitySchedule` | `resources/hvac.rb` |  |
| 23 | **Yes** | `AirLoopHVACUnitarySystem#setControllingZoneorThermostatLocation` | `resources/hvac.rb` |  |
| 24 | **Yes** | `AirLoopHVACUnitarySystem#setCoolingCoil` | `resources/hvac.rb` |  |
| 25 |  | `AirLoopHVACUnitarySystem#setDesignSpecificationMultispeedObject(performance)` | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level override creates an EnergyPlus `UnitarySystemPerformance:Multispeed` object with speed counts, mode, no-load ratio, and per-speed ratios, then sets the unitary's object type and name references. Missing per-speed ratios are written as `Autosize`. |
| 26 | **Yes** | `AirLoopHVACUnitarySystem#setFanPlacement` | `resources/hvac.rb` |  |
| 27 | **Yes** | `AirLoopHVACUnitarySystem#setHeatingCoil` | `resources/hvac.rb` |  |
| 28 | **Yes** | `AirLoopHVACUnitarySystem#setMaximumSupplyAirTemperature` | `resources/hvac.rb` |  |
| 29 | **Yes** | `AirLoopHVACUnitarySystem#setName` | `resources/hvac.rb` |  |
| 30 | **Yes** | `AirLoopHVACUnitarySystem#setSupplyAirFanOperatingModeSchedule` | `resources/hvac.rb` |  |
| 31 | **Yes** | `AirLoopHVACUnitarySystem#setSupplyAirFlowRateDuringCoolingOperation` | `resources/hvac.rb` |  |
| 32 | **Yes** | `AirLoopHVACUnitarySystem#setSupplyAirFlowRateDuringHeatingOperation` | `resources/hvac.rb` |  |
| 33 | **Yes** | `AirLoopHVACUnitarySystem#setSupplyAirFlowRateWhenNoCoolingorHeatingisRequired` | `resources/hvac.rb` |  |
| 34 | **Yes** | `AirLoopHVACUnitarySystem#setSupplyFan` | `resources/hvac.rb` |  |
| 35 | **Yes** | `AirLoopHVACUnitarySystem#supplyFan` | `resources/airflow.rb` |  |
| 36 | **Yes** | `AirLoopHVACUnitarySystem.new` | `resources/hvac.rb` |  |
| 37 | **Yes** | `AirLoopHVACZoneMixer#setName` | `resources/hvac.rb` |  |
| 38 | **Yes** | `AirLoopHVACZoneSplitter#setName` | `resources/hvac.rb` |  |
| 39 | **Yes** | `AirTerminalSingleDuctConstantVolumeNoReheat#setMaximumAirFlowRate` | `resources/hvac.rb` |  |
| 40 | **Yes** | `AirTerminalSingleDuctConstantVolumeNoReheat#setName` | `resources/hvac.rb` |  |
| 41 |  | `AirTerminalSingleDuctUncontrolled.new(model, schedule)` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim returns the native `AirTerminalSingleDuctConstantVolumeNoReheat`, matching the legacy IDF. The previous VAV substitute caused HVAC iteration-limit warnings and increased unmet cooling in the variable-speed desuperheater sample. Explicit VAV terminals are unchanged. |
| 42 |  | `AvailabilityManagerDifferentialThermostat#setColdNode` | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the node fields. |
| 43 |  | `AvailabilityManagerDifferentialThermostat#setHotNode` | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the node fields. |
| 44 | `Native` | `BoilerHotWater#plantLoop` | `resources/waterheater.rb`, `resources/epmodel.rb` | The EPModel optional is empty for the indirect-DHW boiler. EPModel resolves its plant loop by searching plant-loop supply components; OpenStudio 3.12 retains the native relationship. |
| 45 |  | `CoilCoolingDXMultiSpeed#addStage(stage)` | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim writes the cooling stage fields to an extensible group and updates `Number of Speeds` once the second stage is added, as required by the IDD minimum. |
| 46 |  | `CoilCoolingDXMultiSpeed#stages` | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim returns the cooling StageData façades recorded by `addStage`; this supports latent-degradation EMS and airflow checks. The list is process-local and is not reconstructed after model reload, clone, or `Model#addObjects` (EMS setup runs before `merge_unit_models`). |
| 47 |  | `CoilCoolingDXMultiSpeedStageData#energyInputRatioFunctionofFlowFractionCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 48 |  | `CoilCoolingDXMultiSpeedStageData#energyInputRatioFunctionofTemperatureCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 49 |  | `CoilCoolingDXMultiSpeedStageData#grossRatedCoolingCOP` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 50 |  | `CoilCoolingDXMultiSpeedStageData#grossRatedSensibleHeatRatio` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 51 |  | `CoilCoolingDXMultiSpeedStageData#grossRatedTotalCoolingCapacity` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 52 |  | `CoilCoolingDXMultiSpeedStageData#partLoadFractionCorrelationCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 53 |  | `CoilCoolingDXMultiSpeedStageData#ratedAirFlowRate` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 54 |  | `CoilCoolingDXMultiSpeedStageData#totalCoolingCapacityFunctionofFlowFractionCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 55 |  | `CoilCoolingDXMultiSpeedStageData#totalCoolingCapacityFunctionofTemperatureCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 56 |  | `CoilCoolingDXMultiSpeedStageData.new(model, ...)` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel lacks the cooling StageData class; a compatibility class under the legacy namespace collects the existing setter calls for the `addStage` shim. |
| 57 | **Yes** | `CoilCoolingDXSingleSpeed#name` | `resources/hvac.rb` |  |
| 58 | **Yes** | `CoilCoolingDXSingleSpeed#setCondenserType` | `resources/hvac.rb` |  |
| 59 | **Yes** | `CoilCoolingDXSingleSpeed#setCrankcaseHeaterCapacity` | `resources/hvac.rb` |  |
| 60 | **Yes** | `CoilCoolingDXSingleSpeed#setLatentCapacityTimeConstant` | `resources/hvac.rb` |  |
| 61 | **Yes** | `CoilCoolingDXSingleSpeed#setMaximumCyclingRate` | `resources/hvac.rb` |  |
| 62 | **Yes** | `CoilCoolingDXSingleSpeed#setName` | `resources/hvac.rb` |  |
| 63 | **Yes** | `CoilCoolingDXSingleSpeed#setNominalTimeForCondensateRemovalToBegin` | `resources/hvac.rb` |  |
| 64 | **Yes** | `CoilCoolingDXSingleSpeed#setRatedAirFlowRate` | `resources/hvac.rb` |  |
| 65 | **Yes** | `CoilCoolingDXSingleSpeed#setRatedCOP` | `resources/hvac.rb` |  |
| 66 | **Yes** | `CoilCoolingDXSingleSpeed#setRatedSensibleHeatRatio` | `resources/hvac.rb` |  |
| 67 | **Yes** | `CoilCoolingDXSingleSpeed#setRatedTotalCoolingCapacity` | `resources/hvac.rb` |  |
| 68 | **Yes** | `CoilCoolingDXSingleSpeed#setRatioOfInitialMoistureEvaporationRateAndSteadyStateLatentCapacity` | `resources/hvac.rb` |  |
| 69 | **Yes** | `CoilCoolingDXSingleSpeed.new` | `resources/hvac.rb` |  |
| 70 | **Yes** | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` | `resources/hvac.rb` | Native; returns typed SpeedData objects with the Model accessor names used for rated flows, capacities, COPs, and airflow curves (no longer crashes, likely since the OpenStudio 8c3aedc554 SWIG submodule load-order fix). |
| 71 | **Yes** | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#energyInputRatioFunctionofAirFlowFractionCurve` | `resources/hvac.rb` |  |
| 72 | **Yes** | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedCoolingCOP` | `tests/test_hvac.rb` | Used by unit tests. |
| 73 | **Yes** | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedTotalCoolingCapacity` | `tests/test_hvac.rb` | Used by unit tests. |
| 74 | **Yes** | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitRatedAirFlowRate` | `resources/hvac.rb` |  |
| 75 | **Yes** | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitRatedWaterFlowRate` | `resources/hvac.rb` |  |
| 76 | **Yes** | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#totalCoolingCapacityFunctionofAirFlowFractionCurve` | `resources/hvac.rb` |  |
| 77 |  | `CoilHeatingDXMultiSpeed#addStage(stage)` | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim writes the heating stage fields to an extensible group and updates `Number of Speeds` once the second stage is added, as required by the IDD minimum. |
| 78 |  | `CoilHeatingDXMultiSpeed#stages` | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim returns the heating StageData façades recorded by `addStage`; this supports backup staging and airflow checks. The list is process-local and is not reconstructed after model reload, clone, or `Model#addObjects` (EMS setup runs before `merge_unit_models`). |
| 79 |  | `CoilHeatingDXMultiSpeedStageData#energyInputRatioFunctionofFlowFractionCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 80 |  | `CoilHeatingDXMultiSpeedStageData#energyInputRatioFunctionofTemperatureCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 81 |  | `CoilHeatingDXMultiSpeedStageData#grossRatedHeatingCapacity` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 82 |  | `CoilHeatingDXMultiSpeedStageData#grossRatedHeatingCOP` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 83 |  | `CoilHeatingDXMultiSpeedStageData#heatingCapacityFunctionofFlowFractionCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 84 |  | `CoilHeatingDXMultiSpeedStageData#heatingCapacityFunctionofTemperatureCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 85 |  | `CoilHeatingDXMultiSpeedStageData#partLoadFractionCorrelationCurve` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 86 |  | `CoilHeatingDXMultiSpeedStageData#ratedAirFlowRate` | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 87 |  | `CoilHeatingDXMultiSpeedStageData.new(model, ...)` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel lacks the heating StageData class; a compatibility class under the legacy namespace collects the existing setter calls for the `addStage` shim. |
| 88 |  | `CoilHeatingElectricMultiStage#addStage` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| 89 |  | `CoilHeatingElectricMultiStage#stages` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| 90 |  | `CoilHeatingElectricMultiStageStageData.new(model)` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| 91 | **Yes** | `CoilHeatingGas#fuelType` | `resources/output.rb` |  |
| 92 | **Yes** | `CoilHeatingGas#name` | `resources/hvac.rb` |  |
| 93 | **Yes** | `CoilHeatingGas#setFuelType` | `resources/model.rb` |  |
| 94 | **Yes** | `CoilHeatingGas#setGasBurnerEfficiency` | `resources/model.rb` |  |
| 95 | **Yes** | `CoilHeatingGas#setName` | `resources/model.rb` |  |
| 96 | **Yes** | `CoilHeatingGas#setNominalCapacity` | `resources/model.rb` |  |
| 97 | **Yes** | `CoilHeatingGas#setOffCycleParasiticGasLoad` | `resources/model.rb` |  |
| 98 | **Yes** | `CoilHeatingGas#setOnCycleParasiticElectricLoad` | `resources/model.rb` |  |
| 99 | **Yes** | `CoilHeatingGas.new` | `resources/model.rb` |  |
| 100 | `Native` | `CoilHeatingWaterBaseboard.new(model)` | `resources/model.rb`, `resources/epmodel.rb` | Native constructor leaves the required `Heating Design Capacity Per Floor Area` and `Fraction of Autosized Heating Design Capacity` fields blank, so `ZoneHVACBaseboardConvectiveWater.new` (whose `setHeatingCoil` copies them from the given coil) logs `BOOST_ASSERT`s that fail the run.log check (e.g., `base-hvac-multiple.xml`). Shim initializes them to 0.0 and 0.8, as OpenStudio 3.12's constructor does. |
| 101 | **Yes** | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` | `resources/hvac.rb` | Native; returns typed SpeedData objects with the Model accessor names used for rated flows, capacities, COPs, and airflow curves (no longer crashes, likely since the OpenStudio 8c3aedc554 SWIG submodule load-order fix). |
| 102 | **Yes** | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#energyInputRatioFunctionofAirFlowFractionCurve` | `resources/hvac.rb` |  |
| 103 | **Yes** | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedHeatingCapacity` | `tests/test_hvac.rb` | Used by unit tests. |
| 104 | **Yes** | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedHeatingCOP` | `tests/test_hvac.rb` | Used by unit tests. |
| 105 | **Yes** | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitRatedAirFlow` | `resources/hvac.rb` |  |
| 106 | **Yes** | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitRatedWaterFlowRate` | `resources/hvac.rb` |  |
| 107 | **Yes** | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#totalHeatingCapacityFunctionofAirFlowFractionCurve` | `resources/hvac.rb` |  |
| 108 |  | `CoilWaterHeatingDesuperheater#addToHeatRejectionTarget(tank)` | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim attaches the tank and connects a pair of nodes between the coil and the tank's source side. |
| 109 |  | `CoilWaterHeatingDesuperheater#heatRejectionTarget` | tests, `resources/epmodel.rb` | Used by unit tests. Shim returns the `Tank Name` target. |
| 110 | `Native` | `CoilWaterHeatingDesuperheater#setHeatingSource(coil)` | `resources/waterheater.rb`, `resources/epmodel.rb` | Native setter writes the source pointer but not `Heating Source Object Type`; shim sets the type from the source coil. |
| 111 | **Yes** | `Construction#name` | `resources/airflow.rb` |  |
| 112 | **Yes** | `Construction#reverseConstruction` | `resources/constructions.rb` |  |
| 113 | **Yes** | `Construction#setLayers` | `resources/model.rb` |  |
| 114 | **Yes** | `Construction#setName` | `resources/model.rb` |  |
| 115 | **Yes** | `Construction.new(model)` | `resources/model.rb` |  |
| 116 |  | `ConstructionBase#uFactor(film_resistance)` | `resources/constructions.rb`, `resources/epmodel.rb` | Missing EPModel method, used by `check_surface_assembly_rvalue` to verify construction R-values against HPXML assembly R-values. Shim returns 1 / (film resistance + the layers' thermal resistances) for opaque layered constructions, the glazing U-factor for a single simple glazing layer, and an empty optional otherwise, matching OpenStudio 3.12. |
| 117 | `Native` | `ControllerOutdoorAir#setMinimumFractionofOutdoorAirSchedule(schedule)` | `resources/hvac.rb`, `resources/epmodel.rb` | Native setter rejects schedules with discrete `OnOff` type limits (e.g., `alwaysOnDiscreteSchedule`, which makes evaporative cooler loops 100% outdoor air); OpenStudio 3.12 and EnergyPlus accept them. Because the rejected call logs `Cannot set the minimum fraction of outdoor air schedule because its schedule type limits are incompatible.` (failing the run.log check), the shim writes the field pointer directly for schedules with `Discrete` numeric type limits and calls the native setter otherwise. Without it, evaporative cooler results differed substantially (e.g., 4x cooling fan energy, 138 unmet hours). |
| 118 | **Yes** | `ConvergenceLimits#setMaximumHVACIterations` | `resources/simcontrols.rb` |  |
| 119 | **Yes** | `ConvergenceLimits#setMinimumSystemTimestep` | `resources/simcontrols.rb` |  |
| 120 | **Yes** | `CurveQuadratic#setCoefficient1Constant` | `resources/model.rb` |  |
| 121 | **Yes** | `CurveQuadratic#setCoefficient2x` | `resources/model.rb` |  |
| 122 | **Yes** | `CurveQuadratic#setCoefficient3xPOW2` | `resources/model.rb` |  |
| 123 | **Yes** | `CurveQuadratic#setMaximumCurveOutput` | `resources/model.rb` |  |
| 124 | **Yes** | `CurveQuadratic#setMaximumValueofx` | `resources/model.rb` |  |
| 125 | **Yes** | `CurveQuadratic#setMinimumCurveOutput` | `resources/model.rb` |  |
| 126 | **Yes** | `CurveQuadratic#setMinimumValueofx` | `resources/model.rb` |  |
| 127 | **Yes** | `CurveQuadratic#setName` | `resources/model.rb` |  |
| 128 | **Yes** | `CurveQuadratic.new` | `resources/model.rb` |  |
| 129 | **Yes** | `ElectricEquipment#definition` | tests | Used by unit tests. Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 130 | **Yes** | `ElectricEquipment#electricEquipmentDefinition` | tests | Used by unit tests. Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 131 | **Yes** | `ElectricEquipment#endUseSubcategory` | `resources/output.rb` |  |
| 132 | **Yes** | `ElectricEquipment#multiplier` | tests | Used by unit tests. Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 133 | **Yes** | `ElectricEquipment#name` | `resources/airflow.rb` |  |
| 134 | **Yes** | `ElectricEquipment#schedule` | tests | Used by unit tests. Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 135 | **Yes** | `ElectricEquipment#setEndUseSubcategory` | `resources/model.rb` |  |
| 136 | **Yes** | `ElectricEquipment#setName` | `resources/model.rb` |  |
| 137 | `Native` | `ElectricEquipment#setSchedule(schedule)` | `resources/model.rb`, `resources/epmodel.rb` | Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. Shim supplies the legacy `Fractional` type limits, reused by name, when the schedule has none (the native setter adds a new, suffixed limits object for each schedule; needed for detailed `ScheduleFile` schedules created without limits), then removes the default schedules the instance constructor created once unused. |
| 138 | **Yes** | `ElectricEquipment#setSpace(space)` | `resources/model.rb` | Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 139 | **Yes** | `ElectricEquipment#space` | `resources/output.rb` | Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 140 |  | `ElectricEquipment.new(definition)` | `resources/model.rb`, `resources/epmodel.rb` | EPModel `ElectricEquipment` is the combined EnergyPlus object, whose constructor takes a model; shim returns `ElectricEquipmentInstance.new(definition)` (EnergyPlus `ElectricEquipment:Instance`). |
| 141 | **Yes** | `ElectricEquipmentDefinition#setDesignLevel` | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 142 | **Yes** | `ElectricEquipmentDefinition#setFractionLatent` | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 143 | **Yes** | `ElectricEquipmentDefinition#setFractionLost` | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 144 | **Yes** | `ElectricEquipmentDefinition#setFractionRadiant` | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 145 | **Yes** | `ElectricEquipmentDefinition#setName` | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 146 | **Yes** | `ElectricEquipmentDefinition.new(model)` | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 147 | **Yes** | `ElectricLoadCenterDistribution#addGenerator(generator)` | `resources/generator.rb`, `resources/pv.rb` | Native; like OpenStudio 3.12 it creates the `ElectricLoadCenter:Generators` list, copies the rated power onto the row, and sets `Baseload` if no operation scheme was specified. |
| 148 | **Yes** | `ElectricLoadCenterDistribution#electricalStorage` | `resources/output.rb` |  |
| 149 | **Yes** | `ElectricLoadCenterDistribution#generators` | `resources/output.rb` | Returns `Generator` objects; casts such as `to_GeneratorPVWatts` work on them. |
| 150 | **Yes** | `ElectricLoadCenterDistribution#inverter` | `resources/output.rb` |  |
| 151 | **Yes** | `ElectricLoadCenterDistribution#setElectricalStorage(storage)` | `resources/battery.rb` |  |
| 152 | **Yes** | `ElectricLoadCenterDistribution#setInverter(inverter)` | `resources/pv.rb` | Native; like OpenStudio 3.12 it sets `DirectCurrentWithInverter` if no bus type was specified. |
| 153 | **Yes** | `ElectricLoadCenterDistribution#setStorageChargePowerFractionSchedule` | `resources/battery.rb` | Native; supplies legacy `Fractional` type limits to schedules without them. |
| 154 | **Yes** | `ElectricLoadCenterDistribution#setStorageConverter` | `resources/battery.rb` |  |
| 155 | **Yes** | `ElectricLoadCenterDistribution#setStorageDischargePowerFractionSchedule` | `resources/battery.rb` | Native; supplies legacy `Fractional` type limits to schedules without them. |
| 156 | **Yes** | `ElectricLoadCenterDistribution#storageChargePowerFractionSchedule` | `resources/vehicle.rb` |  |
| 157 | **Yes** | `ElectricLoadCenterDistribution#storageConverter` | `tests/test_battery.rb`, `tests/test_vehicle.rb` | Used by unit tests. |
| 158 | **Yes** | `ElectricLoadCenterDistribution#storageDischargePowerFractionSchedule` | `resources/vehicle.rb` |  |
| 159 | **Yes** | `ElectricLoadCenterStorageLiIonNMCBattery#setThermalZone` | `resources/battery.rb`, `tests/test_battery.rb` |  |
| 160 | **Yes** | `ElectricLoadCenterStorageLiIonNMCBattery#thermalZone` | `resources/battery.rb`, `tests/test_battery.rb` |  |
| 161 | `Native` | `EnergyManagementSystemActuator#actuatedComponent` | `resources/airflow.rb` | Native resolves the component by its name, so for an OtherEquipment it can return the same-named OtherEquipment:Definition (losing the shared mech vent preconditioning `HPXML_ID` and system uses, nondeterministically). The shim returns the component recorded by the constructor shim. |
| 162 | **Yes** | `EnergyManagementSystemActuator#name` | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/waterheater.rb` |  |
| 163 | **Yes** | `EnergyManagementSystemActuator#setName` | `resources/model.rb` |  |
| 164 | `Native` | `EnergyManagementSystemActuator.new(model_object, component_type, control_type)` | `resources/model.rb`, `resources/epmodel.rb` | EPModel path uses the constructor without a space argument; OpenStudio 3.12 retains its SpaceLoadInstance branch. EPModel stores the actuated component name as text, so the constructor shim adds [rename tracking](#recurring-terms). |
| 165 | **Yes** | `EnergyManagementSystemGlobalVariable#<=>` | `ReportSimulationOutput/measure.rb` |  |
| 166 | **Yes** | `EnergyManagementSystemGlobalVariable#handle` | `resources/airflow.rb` |  |
| 167 | **Yes** | `EnergyManagementSystemGlobalVariable#name` | `resources/airflow.rb` | Returns the Erl variable name only on the typed object (see `Model#objects`). |
| 168 | **Yes** | `EnergyManagementSystemGlobalVariable#setName` | `resources/model.rb` | Used by [unit merging](#recurring-terms). Writes the Erl variable name. |
| 169 | **Yes** | `EnergyManagementSystemGlobalVariable.new` | `resources/model.rb` |  |
| 170 | `Native` | `EnergyManagementSystemOutputVariable#emsVariableObject` | `resources/model.rb` | Used by [unit merging](#recurring-terms), only in the OpenStudio 3.12 branch. EPModel stores the Erl name and finds the EMS object that currently has it, while OpenStudio 3.12 returns an object only for output variables made with one (whose renames propagate); HPXML makes them with a name, so under EPModel `merge_unit_models` always renames the EMS variable name. |
| 171 | **Yes** | `EnergyManagementSystemOutputVariable#name` | `ReportSimulationOutput/measure.rb` |  |
| 172 | `Native` | `EnergyManagementSystemOutputVariable#setEMSProgramOrSubroutineName(program)` | `resources/model.rb`, `resources/epmodel.rb` | EPModel stores the program name as text (plain alpha in the EnergyPlus IDD), so it does not follow renames as in OpenStudio 3.12. Shim records the program for [rename tracking](#recurring-terms) and calls the native setter; without it, unit-merged EMS output variables name the unprefixed program and EnergyPlus fails (e.g., `base-bldgtype-mf-whole-building.xml`). |
| 173 | **Yes** | `EnergyManagementSystemOutputVariable#setName` | `resources/model.rb` |  |
| 174 | **Yes** | `EnergyManagementSystemOutputVariable#setTypeOfDataInVariable` | `resources/model.rb` |  |
| 175 | **Yes** | `EnergyManagementSystemOutputVariable#setUnits` | `resources/model.rb` |  |
| 176 | **Yes** | `EnergyManagementSystemOutputVariable#setUpdateFrequency` | `resources/model.rb` |  |
| 177 | **Yes** | `EnergyManagementSystemOutputVariable.new` | `resources/model.rb` | |
| 178 | **Yes** | `EnergyManagementSystemProgram#addLine(line)` | `resources/hvac.rb` | Removes CR/LF and commas and keeps `!` comments as field comments. |
| 179 | **Yes** | `EnergyManagementSystemProgram#lines` | `resources/model.rb` | Used by [unit merging](#recurring-terms). Returns newline-terminated lines with any comment, like OpenStudio 3.x. |
| 180 | **Yes** | `EnergyManagementSystemProgram#name` | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/output.rb`, `resources/waterheater.rb` |  |
| 181 | **Yes** | `EnergyManagementSystemProgram#setLines(lines)` | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 182 | **Yes** | `EnergyManagementSystemProgram#setName` | `resources/model.rb` |  |
| 183 | **Yes** | `EnergyManagementSystemProgram.new` | `resources/model.rb` |  |
| 184 | **Yes** | `EnergyManagementSystemProgramCallingManager#addProgram` | `resources/model.rb` |  |
| 185 | **Yes** | `EnergyManagementSystemProgramCallingManager#setCallingPoint` | `resources/model.rb` |  |
| 186 | **Yes** | `EnergyManagementSystemProgramCallingManager#setName` | `resources/model.rb` |  |
| 187 | **Yes** | `EnergyManagementSystemProgramCallingManager.new` | `resources/model.rb` |  |
| 188 | **Yes** | `EnergyManagementSystemSensor#keyName` | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 189 | **Yes** | `EnergyManagementSystemSensor#name` | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/output.rb`, `resources/waterheater.rb` |  |
| 190 | **Yes** | `EnergyManagementSystemSensor#setKeyName` | `resources/model.rb` |  |
| 191 | **Yes** | `EnergyManagementSystemSensor#setName` | `resources/model.rb` |  |
| 192 | **Yes** | `EnergyManagementSystemSensor#setOutputVariableOrMeterName` | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 193 | **Yes** | `EnergyManagementSystemSensor.new(model, output_var_or_meter_name)` | `resources/model.rb` |  |
| 194 | **Yes** | `EnergyManagementSystemSubroutine#addLine(line)` | `resources/airflow.rb` | Same as `EnergyManagementSystemProgram#addLine`. |
| 195 | **Yes** | `EnergyManagementSystemSubroutine#lines` | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 196 | **Yes** | `EnergyManagementSystemSubroutine#name` | `resources/airflow.rb` |  |
| 197 | **Yes** | `EnergyManagementSystemSubroutine#setLines(lines)` | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 198 | **Yes** | `EnergyManagementSystemSubroutine#setName` | `resources/model.rb` |  |
| 199 | **Yes** | `EnergyManagementSystemSubroutine.new` | `resources/model.rb` |  |
| 200 | `Native` | `EnergyManagementSystemTrendVariable.new(model, ems_object)` | `resources/model.rb`, `resources/epmodel.rb` | EPModel stores the EMS object's Erl name, which does not follow renames as in OpenStudio 3.12; constructor shim adds [rename tracking](#recurring-terms). |
| 201 | `Native` | `EvaporativeCoolerDirectResearchSpecial.new(model, availability_schedule)` | `resources/hvac.rb`, `resources/epmodel.rb` | Native constructor takes only the model; shim sets the availability schedule. |
| 202 | `Native` | `FanSystemModel#addSpeed` | `resources/hvac.rb`, `resources/epmodel.rb` | Native call writes speed groups but leaves `Number of Speeds` blank. The shim writes the actual count for both EMS sensor setup and direct IDF export. |
| 203 | **Yes** | `FanSystemModel#designMaximumAirFlowRate` | `resources/airflow.rb` |  |
| 204 | **Yes** | `FanSystemModel#name` | `resources/airflow.rb`, `resources/hvac.rb` |  |
| 205 | `Native` | `FanSystemModel#numberofSpeeds` | `resources/airflow.rb`, `resources/hvac.rb`, `resources/epmodel.rb` | Native getter returns 0 for a fan without speeds, where OpenStudio 3.12 returns 1; shim returns 1 then, and otherwise the `Number of Speeds` count written by the `addSpeed` shim. |
| 206 | **Yes** | `FanSystemModel#outletModelObject` | `resources/hvac.rb` | EPModel latent-degradation EMS sensors use the actual fan outlet node name; OpenStudio 3.12 retains its translator-generated node name. |
| 207 | **Yes** | `FanSystemModel#setAvailabilitySchedule` | `resources/model.rb` |  |
| 208 | **Yes** | `FanSystemModel#setDesignMaximumAirFlowRate` | `resources/model.rb` |  |
| 209 | **Yes** | `FanSystemModel#setDesignPowerSizingMethod` | `resources/model.rb` |  |
| 210 | **Yes** | `FanSystemModel#setElectricPowerFunctionofFlowFractionCurve` | `resources/hvac.rb` |  |
| 211 | **Yes** | `FanSystemModel#setElectricPowerPerUnitFlowRate` | `resources/model.rb` |  |
| 212 | **Yes** | `FanSystemModel#setEndUseSubcategory` | `resources/model.rb` |  |
| 213 | **Yes** | `FanSystemModel#setMotorEfficiency` | `resources/model.rb` |  |
| 214 | **Yes** | `FanSystemModel#setMotorInAirStreamFraction` | `resources/model.rb` |  |
| 215 | **Yes** | `FanSystemModel#setName` | `resources/model.rb` |  |
| 216 | **Yes** | `FanSystemModel#setSpeedControlMethod` | `resources/model.rb` |  |
| 217 | `Native` | `FanSystemModel.new(model)` | `resources/hvac.rb`, `resources/model.rb`, `resources/epmodel.rb` | EPModel constructors create an unnamed `Schedule:Constant` as the availability schedule, orphaned once a real schedule is set (some other setters, e.g. the water heater ones, do clean up their replaced defaults). Constructor shim defaults to `alwaysOnDiscreteSchedule` as 3.12 does and removes the placeholder, so in-model `ScheduleConstant` counts match 3.12 (`tests/test_schedules.rb`). |
| 218 |  | `ForwardTranslator#setExcludeLCCObjects` | `resources/meta_measure.rb` | OpenStudio 3.12 only (see `ForwardTranslator#translateModel`). |
| 219 |  | `ForwardTranslator#translateModel(model)` | `resources/meta_measure.rb` | OpenStudio 3.12 only; the legacy ForwardTranslator accepts only OpenStudio Model. The EPModel branch exports with `Model#toIdfFile` and applies [Direct IDF Export Normalization](#direct-idf-export-normalization). |
| 220 | **Yes** | `FoundationKiva#addCustomBlock(material, depth, x, z)` | `resources/constructions.rb` |  |
| 221 | **Yes** | `FoundationKiva#customBlocks` | `resources/constructions.rb`, tests |  |
| 222 | **Yes** | `FoundationKiva#exteriorHorizontalInsulationMaterial` | tests |  |
| 223 | **Yes** | `FoundationKiva#exteriorVerticalInsulationMaterial` | tests |  |
| 224 | **Yes** | `FoundationKiva#interiorHorizontalInsulationMaterial` | tests |  |
| 225 | **Yes** | `FoundationKiva#interiorVerticalInsulationMaterial` | tests |  |
| 226 | **Yes** | `FoundationKiva#numberofCustomBlocks` | tests |  |
| 227 | **Yes** | `FoundationKiva#setExteriorHorizontalInsulationMaterial(material)` | `resources/constructions.rb` |  |
| 228 | **Yes** | `FoundationKiva#setExteriorVerticalInsulationMaterial(material)` | `resources/constructions.rb` |  |
| 229 | **Yes** | `FoundationKiva#setInitialIndoorAirTemperature` | `resources/constructions.rb` |  |
| 230 | **Yes** | `FoundationKiva#setInteriorHorizontalInsulationMaterial(material)` | `resources/constructions.rb` |  |
| 231 | **Yes** | `FoundationKiva#setInteriorVerticalInsulationMaterial(material)` | `resources/constructions.rb` |  |
| 232 | **Yes** | `FoundationKiva#setWallDepthBelowSlab` | `resources/constructions.rb` |  |
| 233 | **Yes** | `FoundationKiva#setWallHeightAboveGrade` | `resources/constructions.rb` |  |
| 234 | **Yes** | `FoundationKiva.new(model)` | `resources/constructions.rb` |  |
| 235 | **Yes** | `FoundationKivaSettings#setDeepGroundBoundaryCondition` | `resources/constructions.rb` |  |
| 236 | **Yes** | `FoundationKivaSettings#setDeepGroundDepth` | `resources/constructions.rb` |  |
| 237 | **Yes** | `FoundationKivaSettings#setFarFieldWidth` | `resources/constructions.rb` |  |
| 238 | **Yes** | `FoundationKivaSettings#setGroundSolarAbsorptivity` | `resources/constructions.rb` |  |
| 239 | **Yes** | `FoundationKivaSettings#setGroundSurfaceRoughness` | `resources/constructions.rb` |  |
| 240 | **Yes** | `FoundationKivaSettings#setGroundThermalAbsorptivity` | `resources/constructions.rb` |  |
| 241 | **Yes** | `FoundationKivaSettings#setMaximumCellGrowthCoefficient` | `resources/constructions.rb` |  |
| 242 | **Yes** | `FoundationKivaSettings#setMinimumCellDimension` | `resources/constructions.rb` |  |
| 243 | **Yes** | `FoundationKivaSettings#setSimulationTimestep` | `resources/constructions.rb` |  |
| 244 | **Yes** | `FoundationKivaSettings#setSoilConductivity` | `resources/constructions.rb` |  |
| 245 | **Yes** | `FoundationKivaSettings#setSoilDensity` | `resources/constructions.rb` |  |
| 246 | **Yes** | `FoundationKivaSettings#setSoilSpecificHeat` | `resources/constructions.rb` |  |
| 247 | `Native` | `GeneratorMicroTurbine#electricalEfficiencyFunctionofPartLoadRatioCurve` | `resources/generator.rb` | Only the OpenStudio 3.12 branch calls this, to delete the default curve its constructor creates before setting HPXML's curve. EPModel returns an `OptionalCurve`, empty because its constructor creates no curves, so that use wouldn't work as-is; there's nothing to delete. |
| 248 | `Native` | `GeneratorMicroTurbine#electricalEfficiencyFunctionofTemperatureCurve` | `resources/generator.rb` | Only the OpenStudio 3.12 branch calls this, to delete the default curve its constructor creates before setting HPXML's curve. EPModel returns an `OptionalCurve`, empty because its constructor creates no curves, so that use wouldn't work as-is; there's nothing to delete. |
| 249 | `Native` | `GeneratorMicroTurbine#electricalPowerFunctionofTemperatureandElevationCurve` | `resources/generator.rb` | Only the OpenStudio 3.12 branch calls this, to delete the default curve its constructor creates before setting HPXML's curve. EPModel returns an `OptionalCurve`, empty because its constructor creates no curves, so that use wouldn't work as-is; there's nothing to delete. |
| 250 | **Yes** | `GeneratorMicroTurbine#setElectricalEfficiencyFunctionofPartLoadRatioCurve(curve)` | `resources/generator.rb` |  |
| 251 | **Yes** | `GeneratorMicroTurbine#setElectricalEfficiencyFunctionofTemperatureCurve(curve)` | `resources/generator.rb` |  |
| 252 | **Yes** | `GeneratorMicroTurbine#setElectricalPowerFunctionofTemperatureandElevationCurve(curve)` | `resources/generator.rb` |  |
| 253 | **Yes** | `GeneratorPVWatts.new(model, capacity)` | `resources/pv.rb` |  |
| 254 | **Yes** | `GroundHeatExchangerVertical#addGFunction(lnValue, gValue)` | `resources/hvac.rb` |  |
| 255 | **Yes** | `GroundHeatExchangerVertical#boreHoleLength` | `resources/hvac.rb` |  |
| 256 | **Yes** | `GroundHeatExchangerVertical#boreHoleRadius` | `resources/hvac.rb` |  |
| 257 | **Yes** | `GroundHeatExchangerVertical#designFlowRate` | `resources/hvac.rb` |  |
| 258 | **Yes** | `GroundHeatExchangerVertical#gFunctionReferenceRatio` | `resources/hvac.rb` |  |
| 259 | **Yes** | `GroundHeatExchangerVertical#gFunctions` | `resources/hvac.rb` |  |
| 260 |  | `GroundHeatExchangerVertical#groundTemperature` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to `undisturbedGroundTemperatureModel().averageSoilSurfaceTemperature`. No direct EnergyPlus field; temperature is managed by undisturbed ground model. |
| 261 | **Yes** | `GroundHeatExchangerVertical#groundThermalConductivity` | `resources/hvac.rb` |  |
| 262 | **Yes** | `GroundHeatExchangerVertical#groundThermalHeatCapacity` | `resources/hvac.rb` |  |
| 263 |  | `GroundHeatExchangerVertical#maximumLengthofSimulation` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim returns default OptionalInt(1). No direct EnergyPlus field; this is a known EPModel limitation. |
| 264 | **Yes** | `GroundHeatExchangerVertical#numberofBoreHoles` | `resources/hvac.rb` |  |
| 265 | **Yes** | `GroundHeatExchangerVertical#removeAllGFunctions` | `resources/hvac.rb` |  |
| 266 | **Yes** | `GroundHeatExchangerVertical#setBoreHoleLength(value)` | `resources/hvac.rb` |  |
| 267 | **Yes** | `GroundHeatExchangerVertical#setBoreHoleRadius(value)` | `resources/hvac.rb` |  |
| 268 | **Yes** | `GroundHeatExchangerVertical#setDesignFlowRate(value)` | `resources/hvac.rb` |  |
| 269 | **Yes** | `GroundHeatExchangerVertical#setGFunctionReferenceRatio(value)` | `resources/hvac.rb` |  |
| 270 |  | `GroundHeatExchangerVertical#setGroundTemperature(temperature)` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to `undisturbedGroundTemperatureModel().setAverageSoilSurfaceTemperature()`. No direct EnergyPlus field; temperature is managed by undisturbed ground model. |
| 271 | **Yes** | `GroundHeatExchangerVertical#setGroundThermalConductivity(value)` | `resources/hvac.rb` |  |
| 272 | **Yes** | `GroundHeatExchangerVertical#setGroundThermalHeatCapacity(value)` | `resources/hvac.rb` |  |
| 273 | **Yes** | `GroundHeatExchangerVertical#setGroutThermalConductivity(value)` | `resources/hvac.rb` |  |
| 274 |  | `GroundHeatExchangerVertical#setMaximumLengthofSimulation(value)` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim silently succeeds (returns true). No direct EnergyPlus field; this is a known EPModel limitation. |
| 275 | **Yes** | `GroundHeatExchangerVertical#setNumberofBoreHoles(value)` | `resources/hvac.rb` |  |
| 276 | **Yes** | `GroundHeatExchangerVertical#setPipeOutDiameter(value)` | `resources/hvac.rb` |  |
| 277 | **Yes** | `GroundHeatExchangerVertical#setPipeThermalConductivity(value)` | `resources/hvac.rb` |  |
| 278 | **Yes** | `GroundHeatExchangerVertical#setPipeThickness(value)` | `resources/hvac.rb` |  |
| 279 | **Yes** | `GroundHeatExchangerVertical#setUTubeDistance(value)` | `resources/hvac.rb` |  |
| 280 | **Yes** | `GroundHeatExchangerVertical#undisturbedGroundTemperatureModel` | `resources/hvac.rb` |  |
| 281 | `Native` | `GroundHeatExchangerVertical.new(model, ground_temperature_model)` | `resources/hvac.rb`, `resources/epmodel.rb` | Constructor shim fills the associated vertical properties object's grout and pipe thermal heat capacities using the legacy ForwardTranslator defaults of 3.90E+06 and 1.77E+06 J/m3-K. EPModel does not currently initialize these required EnergyPlus fields. |
| 282 | **Yes** | `HVACComponent#name` | `resources/airflow.rb` |  |
| 283 | **Yes** | `IdfObject#clone(keepHandle)` | `resources/epmodel.rb` | Clones a model object's backing IDF object before adding the copy to the model for the indirect-DHW loop rebuild. |
| 284 | **Yes** | `InsideSurfaceConvectionAlgorithm#setAlgorithm` | `resources/simcontrols.rb` |  |
| 285 | **Yes** | `InteriorPartitionSurface#setConstruction` | `resources/epmodel.rb` |  |
| 286 | **Yes** | `InteriorPartitionSurface#setName` | `resources/epmodel.rb` |  |
| 287 | **Yes** | `InteriorPartitionSurface#setPointer` | `resources/epmodel.rb` | Sets the Space reference. |
| 288 | **Yes** | `InteriorPartitionSurface#setSurfaceArea` | `resources/epmodel.rb` |  |
| 289 | **Yes** | `InteriorPartitionSurface.new(vertices, model)` | `resources/epmodel.rb` | Underlying object for the InternalMass compatibility façade. |
| 290 |  | `InternalMass#internalMassDefinition` | `resources/constructions.rb` | Returns the façade used for construction assignment. |
| 291 |  | `InternalMass#setName` | `resources/model.rb` | Compatibility façade. |
| 292 |  | `InternalMass#setSpace` | `resources/model.rb` | Compatibility façade. |
| 293 |  | `InternalMass.new(definition)` | `resources/model.rb` | Compatibility façade over `InteriorPartitionSurface`. |
| 294 |  | `InternalMassDefinition#adjacentSurface` | `resources/constructions.rb` | Returns an empty optional; EPModel internal masses have no adjacent surface. |
| 295 |  | `InternalMassDefinition#setConstruction` | `resources/constructions.rb` | Delegates to `InteriorPartitionSurface#setConstruction`. |
| 296 |  | `InternalMassDefinition#setName` | `resources/model.rb` | Delegates to `InteriorPartitionSurface#setName`. |
| 297 |  | `InternalMassDefinition#setSpace` | `resources/model.rb` | Writes the EnergyPlus Space reference. |
| 298 |  | `InternalMassDefinition#setSurfaceArea` | `resources/model.rb` | Delegates to `InteriorPartitionSurface#setSurfaceArea`. |
| 299 |  | `InternalMassDefinition.new(model)` | `resources/model.rb` | Creates an `InteriorPartitionSurface` with placeholder vertices, then sets its explicit area. |
| 300 | **Yes** | `Lights#definition` | tests | Used by unit tests. Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 301 | **Yes** | `Lights#endUseSubcategory` | `resources/output.rb` |  |
| 302 | **Yes** | `Lights#lightsDefinition` | tests | Used by unit tests. Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 303 | **Yes** | `Lights#multiplier` | tests | Used by unit tests. Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 304 | **Yes** | `Lights#schedule` | tests | Used by unit tests. Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 305 | **Yes** | `Lights#setEndUseSubcategory` | `resources/model.rb` |  |
| 306 | **Yes** | `Lights#setName` | `resources/model.rb` |  |
| 307 | `Native` | `Lights#setSchedule(schedule)` | `resources/lighting.rb`, `resources/epmodel.rb` | Native on `LightsInstance`, which `Lights.new(definition)` returns. Shim supplies the legacy `Fractional` type limits, reused by name, when the schedule has none (the native setter adds a new, suffixed limits object for each schedule; needed for detailed `ScheduleFile` schedules created without limits), then removes the default schedules the instance constructor created once unused. |
| 308 | **Yes** | `Lights#setSpace` | `resources/model.rb`, `resources/internal_gains.rb` | Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 309 | **Yes** | `Lights#space` | `resources/output.rb` | Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 310 |  | `Lights.new(definition)` | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | EPModel `Lights` is the combined EnergyPlus object, whose constructor takes a model; shim returns `LightsInstance.new(definition)` (EnergyPlus `Lights:Instance`). |
| 311 | **Yes** | `LightsDefinition#setFractionRadiant` | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 312 | **Yes** | `LightsDefinition#setFractionVisible` | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 313 | **Yes** | `LightsDefinition#setLightingLevel` | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 314 | **Yes** | `LightsDefinition#setName` | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 315 | **Yes** | `LightsDefinition#setReturnAirFraction` | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 316 | **Yes** | `LightsDefinition.new(model)` | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 317 | **Yes** | `MasslessOpaqueMaterial#setName` | `resources/model.rb` |  |
| 318 | **Yes** | `MasslessOpaqueMaterial.new` | `resources/model.rb` |  |
| 319 | **Yes** | `Material#name` | `resources/airflow.rb` |  |
| 320 |  | `MeterCustom#addKeyVarGroup(key, output_variable_or_meter)` | `resources/model.rb`, `resources/epmodel.rb` | Shim appends a group with `Key Name` and `Output Variable or Meter Name` fields. |
| 321 |  | `MeterCustom#keyVarGroups` | `resources/output.rb`, `resources/model.rb`, `resources/epmodel.rb` | Used by multi-unit custom meters. Shim returns `[key, variable]` pairs from the extensible groups, matching OpenStudio 3.x. |
| 322 |  | `MeterCustom#removeAllKeyVarGroups` | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Shim clears the extensible groups; shared with `MeterCustomDecrement`. |
| 323 | **Yes** | `MeterCustom#setFuelType` | `resources/model.rb` |  |
| 324 | **Yes** | `MeterCustom#setName` | `resources/model.rb` |  |
| 325 | **Yes** | `MeterCustom.new` | `resources/model.rb` |  |
| 326 |  | `MeterCustomDecrement#addKeyVarGroup(key, output_variable_or_meter)` | `resources/model.rb`, `resources/epmodel.rb` | Shares the extensible-group shim used by `MeterCustom`. |
| 327 |  | `MeterCustomDecrement#keyVarGroups` | `resources/model.rb`, `resources/epmodel.rb` | Shares the `MeterCustom#keyVarGroups` shim. |
| 328 | **Yes** | `Model#addObject(idf_object)` | `resources/epmodel.rb` | Adds the cloned boiler and pump IDF objects used by the indirect-DHW loop rebuild. |
| 329 | `Native` | `Model#addObjects(objects, check_names)` | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Native copies get new handles, so process-local state keyed by handle (`additionalProperties` features, [virtual space transformation](#recurring-terms)s) doesn't carry over, plain-text name references don't follow `prefix_object_names` renames, and space shading groups still point at the original spaces. Before copying, the shim re-derives provisional `Roof`/`Ceiling` surface types from the boundary condition (as in the export normalization) and refreshes [rename-tracked](#recurring-terms) names. After copying, it carries the features and virtual space transformations to the new handles, and remaps space shading groups (window overhangs) to the copied spaces; otherwise the merged spaces' transformations skip their `Shading:Zone:Detailed` surfaces (unit-multiplier `-10x` overhangs shading the wrong unit). |
| 330 | **Yes** | `Model#alwaysOffDiscreteSchedule` | `resources/hvac.rb`, `resources/meta_measure.rb`, `resources/model.rb`, `resources/schedules.rb` | Unreferenced ones are removed by `remove_unused_schedule_constants` (see [Direct IDF Export Normalization](#direct-idf-export-normalization)). |
| 331 | **Yes** | `Model#alwaysOnDiscreteSchedule` | `resources/airflow.rb`, `resources/hvac.rb`, `resources/model.rb`, `resources/waterheater.rb` |  |
| 332 | **Yes** | `Model#getAirLoopHVACs` | `resources/airflow.rb` |  |
| 333 | **Yes** | `Model#getBoilerHotWaters` | `resources/waterheater.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 334 | **Yes** | `Model#getBuilding` | `resources/output.rb`, `ReportSimulationOutput/measure.rb`, `ReportUtilityBills/measure.rb` |  |
| 335 | **Yes** | `Model#getCoilCoolingDXMultiSpeeds` | `resources/waterheater.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 336 | **Yes** | `Model#getCoilCoolingDXSingleSpeeds` | `resources/waterheater.rb`, `tests/test_epmodel.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 337 | **Yes** | `Model#getCoilCoolingWaterToAirHeatPumpEquationFits` | `resources/waterheater.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 338 | **Yes** | `Model#getCoilCoolingWaterToAirHeatPumpVariableSpeedEquationFits` | `resources/waterheater.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 339 | **Yes** | `Model#getCoilHeatingDXMultiSpeeds` | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 340 | **Yes** | `Model#getCoilHeatingDXSingleSpeeds` | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 341 | **Yes** | `Model#getCoilHeatingElectricMultiStages` | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 342 | **Yes** | `Model#getCoilHeatingElectrics` | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 343 | **Yes** | `Model#getCoilHeatingGass` | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 344 | **Yes** | `Model#getCoilWaterHeatingDesuperheaters` | `tests/test_water_heater.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 345 | **Yes** | `Model#getConstructions` | `resources/airflow.rb` |  |
| 346 | **Yes** | `Model#getConvergenceLimits` | `resources/simcontrols.rb` |  |
| 347 | **Yes** | `Model#getElectricEquipmentDefinitions` | `tests/test_airflow.rb` | Native. |
| 348 | **Yes** | `Model#getElectricLoadCenterDistributions` | `resources/battery.rb`, `resources/output.rb`, `resources/pv.rb`, `resources/vehicle.rb`, `ReportSimulationOutput/measure.rb`, tests | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 349 | **Yes** | `Model#getElectricLoadCenterStorageConverters` | `tests/test_battery.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 350 | **Yes** | `Model#getEnergyManagementSystemGlobalVariables` | `resources/airflow.rb`, `resources/output.rb` |  |
| 351 | **Yes** | `Model#getEnergyManagementSystemPrograms` | `ReportSimulationOutput/measure.rb` |  |
| 352 | **Yes** | `Model#getEnergyManagementSystemSensors` | `resources/airflow.rb`, `resources/hvac.rb`, `resources/output.rb` |  |
| 353 | **Yes** | `Model#getFoundationKivaSettings` | `resources/constructions.rb` |  |
| 354 | **Yes** | `Model#getGroundHeatExchangerVerticals` | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 355 | **Yes** | `Model#getInsideSurfaceConvectionAlgorithm` | `resources/simcontrols.rb` |  |
| 356 |  | `Model#getInternalMassDefinitions` | `tests/test_enclosure.rb`, `resources/epmodel.rb` | Used by unit tests. Shim returns `getInteriorPartitionSurfaces`, like `Model#getInternalMasss`. |
| 357 |  | `Model#getInternalMasss` | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shim returns `getInteriorPartitionSurfaces`, which EPModel exports as EnergyPlus `InternalMass` objects. |
| 358 | **Yes** | `Model#getMaterials` | `resources/airflow.rb` |  |
| 359 |  | `Model#getModelObjects` | `resources/output.rb`, `resources/epmodel.rb` | Shim delegates to `Model#objects`, which returns an Array of typed space load instances and EMS global variables (see `Model#objects`). |
| 360 | **Yes** | `Model#getObjectsByType` | `resources/epmodel.rb` | Enumerates generic shading IDD objects for the shading-group shim. |
| 361 | **Yes** | `Model#getOtherEquipmentDefinitions` | `tests/test_airflow.rb` | Native. |
| 362 | `Native` | `Model#getOtherEquipments` | `resources/hvac.rb`, `resources/epmodel.rb` | Native getter returns the combined EnergyPlus `OtherEquipment` class, not the `OtherEquipmentInstance` objects HPXML creates (see `OtherEquipment.new`). Shim returns `getOtherEquipmentInstances` (likewise `getElectricEquipments`, `getLightss`, and `getPeoples`). Used to count existing equipment for unique names. |
| 363 | **Yes** | `Model#getOutputControlFiles` | `resources/output.rb` |  |
| 364 | **Yes** | `Model#getOutputControlReportingTolerances` | `resources/output.rb` |  |
| 365 | **Yes** | `Model#getOutputJSON` | `resources/output.rb` |  |
| 366 |  | `Model#getOutputMeters` | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 367 | **Yes** | `Model#getOutputTableMonthlys` | `resources/model.rb` |  |
| 368 | **Yes** | `Model#getOutputVariables` | `resources/model.rb` |  |
| 369 | **Yes** | `Model#getOutsideSurfaceConvectionAlgorithm` | `resources/simcontrols.rb` |  |
| 370 | **Yes** | `Model#getPumpVariableSpeeds` | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 371 | **Yes** | `Model#getRunPeriod` | `resources/simcontrols.rb` |  |
| 372 | **Yes** | `Model#getRunPeriodControlDaylightSavingTime` | `resources/location.rb` |  |
| 373 |  | `Model#getScheduleFixedIntervals` | tests, `resources/epmodel.rb` | Used by unit tests. EPModel has no interval schedules (HPXML detailed schedules use ScheduleFile), so the shim returns an empty list. |
| 374 | **Yes** | `Model#getScheduleTypeLimitss` | `resources/model.rb` |  |
| 375 |  | `Model#getShadingSurfaceGroups` | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the process-local groups (see `ShadingSurfaceGroup.new`) that own `Shading:Building:Detailed` or `Shading:Zone:Detailed` objects. |
| 376 | **Yes** | `Model#getShadowCalculation` | `resources/simcontrols.rb` |  |
| 377 | **Yes** | `Model#getSimpleGlazings` | `resources/model.rb` |  |
| 378 | **Yes** | `Model#getSimulationControl` | `resources/simcontrols.rb` |  |
| 379 | **Yes** | `Model#getSite` | `resources/location.rb` |  |
| 380 | **Yes** | `Model#getSiteGroundTemperatureShallow` | `resources/location.rb` |  |
| 381 | **Yes** | `Model#getSiteWaterMainsTemperature` | `resources/hotwater_appliances.rb` |  |
| 382 | **Yes** | `Model#getSolarCollectorFlatPlateWaters` | `tests/test_water_heater.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 383 | **Yes** | `Model#getSolarCollectorIntegralCollectorStorages` | `tests/test_water_heater.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 384 | **Yes** | `Model#getSpaces` | `resources/waterheater.rb` |  |
| 385 | **Yes** | `Model#getStandardOpaqueMaterials` | `resources/model.rb` |  |
| 386 | **Yes** | `Model#getSurfacePropertyExposedFoundationPerimeters` | tests |  |
| 387 | **Yes** | `Model#getSurfaces` | `resources/geometry.rb` |  |
| 388 | **Yes** | `Model#getThermalZones` | `resources/output.rb`, `ReportSimulationOutput/measure.rb` |  |
| 389 | **Yes** | `Model#getTimestep` | `resources/simcontrols.rb` |  |
| 390 |  | `Model#getWeatherFile` | `resources/meta_measure.rb` | Missing EPModel method; called only by the OpenStudio 3.12 branch to find the EPW path. The EPModel branch uses `runner.lastEpwFilePath` (see `OSRunner#setLastEpwFilePath`). |
| 391 | **Yes** | `Model#getYearDescription` | `resources/location.rb`, `resources/schedules.rb`, tests | Native; creates the RunPeriod if missing and stores the calendar year in its year fields. |
| 392 | **Yes** | `Model#getZoneCapacitanceMultiplierResearchSpecial` | `resources/simcontrols.rb` |  |
| 393 | **Yes** | `Model#getZoneHVACDehumidifierDXs` | `resources/output.rb` |  |
| 394 | **Yes** | `Model#getZoneHVACFourPipeFanCoils` | `resources/airflow.rb` |  |
| 395 | `Native` | `Model#objects` | `resources/model.rb`, `resources/meta_measure.rb`, `resources/epmodel.rb` | Native method returns untyped `WorkspaceObject`s, whose `name` is empty for `EnergyManagementSystemGlobalVariable` (EPModel returns the Erl variable name only on the typed object), and which lack the space load instance casts (`to_ElectricEquipmentInstance`, ...; `IdfObject` defines only the casts to the combined objects). Shim substitutes the typed objects so `prefix_object_names` renames them and output lookups (`Outputs.get_object_outputs_by_key`) find the space loads. |
| 396 | **Yes** | `Model#setStrictnessLevel` | `measure.rb` |  |
| 397 | `Native` | `Model#to_s` | `resources/output.rb` | Called only by the OpenStudio 3.12 branch to write the debug `in.osm`; under EPModel it returns EnergyPlus IDF text, so the file is not written (see [Debug Output](#debug-output)). |
| 398 | `Native` | `Model#toIdfFile` | `resources/epmodel.rb`, `resources/meta_measure.rb` | Native export writes the model as-is: it doesn't apply the [virtual space transformation](#recurring-terms)s to the vertices or add the objects and defaults the legacy ForwardTranslator adds (see [Direct IDF Export Normalization](#direct-idf-export-normalization)). EPModel is exported directly because the legacy ForwardTranslator accepts only OpenStudio Model. Shim first applies the virtual space transformations to the vertices, as the legacy ForwardTranslator does. |
| 399 | **Yes** | `Model#workflowJSON` | `resources/model.rb` | `add_schedule_file` registers schedule-file directories with `filePaths`/`addFilePath`; the `ScheduleFile.new` shim resolves file names against them. |
| 400 | **Yes** | `Model#yearDescription` | `resources/location.rb`, `resources/schedules.rb`, tests | Native; empty until a RunPeriod exists, as 3.12 is until a YearDescription exists. |
| 401 | `Native` | `Model.intersectSurfaces(spaces)` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | EPModel spaces have no transformation, so the native function works on each space's vertices relative to the [virtual space transformation](#recurring-terms) rather than in building coordinates. Shim converts each space's vertices to building coordinates, calls the native function, then converts them back. |
| 402 | `Native` | `Model.matchSurfaces(spaces)` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | EPModel spaces have no transformation, so the native function works on each space's vertices relative to the [virtual space transformation](#recurring-terms) rather than in building coordinates. Shim converts each space's vertices to building coordinates, calls the native function, then converts them back. |
| 403 | **Yes** | `Model.new` | `resources/meta_measure.rb` |  |
| 404 | **Yes** | `ModelObject class .iddObjectType` | `resources/model.rb` | `merge_unit_models` finds unique objects by `OpenStudio::Model.const_get(osm_class).iddObjectType`, which returns `OS:` types in OpenStudio 3.x and EnergyPlus types in EPModel. |
| 405 |  | `ModelObject#additionalProperties` | `resources/epmodel.rb` | Returns the process-local compatibility adapter. |
| 406 | `Native` | `ModelObject#clone(model)` | `resources/hvac.rb`, `resources/epmodel.rb` | Most EPModel classes inherit `IdfObject#clone`, which does not add the copy to the model (so casts like `clone.to_ScheduleConstant` fail). Shim adds the copy to the model and returns the typed object via `Model#get<Class>(handle)`, with its features. Classes with their own `clone` (e.g., `Loop`, the `Space` shim) are unaffected; `IdfObject#clone(keep_handle)` still uses the native method. |
| 407 | `Native` | `ModelObject#clone` | `resources/hvac.rb`, `resources/epmodel.rb` | Most EPModel classes inherit `IdfObject#clone`, which does not add the copy to the model (so casts like `clone.to_ScheduleConstant` fail). Shim adds the copy to the model and returns the typed object via `Model#get<Class>(handle)`, with its features. Classes with their own `clone` (e.g., `Loop`, the `Space` shim) are unaffected; `IdfObject#clone(keep_handle)` still uses the native method. |
| 408 |  | `ModelObject#directUseCount` | `resources/meta_measure.rb` | Missing EPModel method; called only by the OpenStudio 3.12 branch to remove unused always-on/off schedules from the translated workspace. The EPModel branch calls `remove_unused_schedule_constants` instead. |
| 409 | **Yes** | `ModelObject#getTarget` | `resources/epmodel.rb` | Resolves object references in association shims. |
| 410 |  | `ModelObject#hasAdditionalProperties` | `resources/output.rb` | Shim reports whether the object has process-local `additionalProperties` features, without creating any. |
| 411 | **Yes** | `ModelObject#iddObject` | `resources/epmodel.rb`, `resources/location.rb`, `resources/schedules.rb` | Used for generic RunPeriod field access and shim field lookup. |
| 412 |  | `ModelObject#iddObjectType` | `resources/output.rb` | Shim returns `iddObject.type`, used to key `get_object_outputs_by_key`'s cache of object types without outputs. EPModel types are EnergyPlus types, not `OS:` types. |
| 413 | **Yes** | `ModelObject#name` | `resources/airflow.rb` |  |
| 414 | **Yes** | `ModelObject#setPointer` | `resources/epmodel.rb` | Used by relationship shims. |
| 415 |  | `ModelObject#to_AdditionalProperties` | `resources/output.rb`, `resources/meta_measure.rb`, `ReportSimulationOutput/measure.rb` | Cast is used only on the OpenStudio 3.12 path; EPModel uses a process-local `additionalProperties` adapter instead of model objects. |
| 416 | **Yes** | `ModelObject#to_AirLoopHVACUnitarySystem` | `resources/airflow.rb` |  |
| 417 | **Yes** | `ModelObject#to_BoilerHotWater` | `resources/output.rb` |  |
| 418 | **Yes** | `ModelObject#to_CoilCoolingDXMultiSpeed` | `resources/output.rb` |  |
| 419 | **Yes** | `ModelObject#to_CoilCoolingDXSingleSpeed` | `resources/output.rb` |  |
| 420 | **Yes** | `ModelObject#to_CoilCoolingWaterToAirHeatPumpEquationFit` | `resources/output.rb` |  |
| 421 | **Yes** | `ModelObject#to_CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit` | `resources/output.rb` |  |
| 422 | **Yes** | `ModelObject#to_CoilHeatingDXMultiSpeed` | `resources/output.rb` |  |
| 423 | **Yes** | `ModelObject#to_CoilHeatingDXSingleSpeed` | `resources/output.rb` |  |
| 424 | **Yes** | `ModelObject#to_CoilHeatingElectric` | `resources/output.rb` |  |
| 425 | **Yes** | `ModelObject#to_CoilHeatingElectricMultiStage` | `resources/output.rb` |  |
| 426 | **Yes** | `ModelObject#to_CoilHeatingGas` | `resources/output.rb` |  |
| 427 | **Yes** | `ModelObject#to_CoilHeatingWaterToAirHeatPumpEquationFit` | `resources/output.rb` |  |
| 428 | **Yes** | `ModelObject#to_CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit` | `resources/output.rb` |  |
| 429 | **Yes** | `ModelObject#to_CoilWaterHeatingAirToWaterHeatPumpWrapped` | `resources/output.rb` |  |
| 430 | **Yes** | `ModelObject#to_CoilWaterHeatingDesuperheater` | `resources/output.rb` |  |
| 431 | `Native` | `ModelObject#to_ElectricEquipment` | `resources/output.rb`, `resources/epmodel.rb` | Shim returns `to_ElectricEquipmentInstance` (the native cast is to the combined EnergyPlus `ElectricEquipment` object). |
| 432 | **Yes** | `ModelObject#to_ElectricLoadCenterInverterPVWatts` | `resources/output.rb` |  |
| 433 | **Yes** | `ModelObject#to_ElectricLoadCenterStorageLiIonNMCBattery` | `resources/output.rb` |  |
| 434 | **Yes** | `ModelObject#to_EnergyManagementSystemOutputVariable` | `resources/output.rb` |  |
| 435 | **Yes** | `ModelObject#to_EvaporativeCoolerDirectResearchSpecial` | `resources/output.rb` |  |
| 436 | **Yes** | `ModelObject#to_FanSystemModel` | `resources/output.rb` |  |
| 437 | **Yes** | `ModelObject#to_GeneratorMicroTurbine` | `resources/output.rb` |  |
| 438 | **Yes** | `ModelObject#to_GeneratorPVWatts` | `resources/output.rb` |  |
| 439 | `Native` | `ModelObject#to_Lights` | `resources/output.rb`, `resources/epmodel.rb` | Shim returns `to_LightsInstance` (the native cast is to the combined EnergyPlus `Lights` object). |
| 440 | **Yes** | `ModelObject#to_Node` | `resources/airflow.rb` |  |
| 441 | `Native` | `ModelObject#to_OtherEquipment` | `resources/output.rb`, `resources/epmodel.rb` | Shim returns `to_OtherEquipmentInstance` (the native cast is to the combined EnergyPlus `OtherEquipment` object). |
| 442 | **Yes** | `ModelObject#to_PumpConstantSpeed` | `resources/output.rb` |  |
| 443 | **Yes** | `ModelObject#to_ScheduleConstant` | `resources/schedules.rb` |  |
| 444 | **Yes** | `ModelObject#to_SpaceLoadInstance` | `resources/model.rb` | Called only by the OpenStudio 3.12 branch of `Model.add_ems_actuator`. The native cast works (verified on an `OtherEquipmentInstance`); the EPModel branch doesn't need it because the EPModel actuator constructor takes no space argument (see `EnergyManagementSystemActuator.new`). |
| 445 | **Yes** | `ModelObject#to_WaterHeaterMixed` | `resources/output.rb` |  |
| 446 | **Yes** | `ModelObject#to_WaterHeaterStratified` | `resources/output.rb` |  |
| 447 | **Yes** | `ModelObject#to_WaterUseConnections` | `resources/output.rb` |  |
| 448 | **Yes** | `ModelObject#to_WaterUseEquipment` | `resources/output.rb` |  |
| 449 | **Yes** | `ModelObject#to_ZoneHVACBaseboardConvectiveElectric` | `resources/output.rb` |  |
| 450 | **Yes** | `ModelObject#to_ZoneHVACBaseboardConvectiveWater` | `resources/output.rb` |  |
| 451 | **Yes** | `ModelObject#to_ZoneHVACDehumidifierDX` | `resources/output.rb` |  |
| 452 | **Yes** | `Node#airLoopHVAC` | `resources/airflow.rb` |  |
| 453 | **Yes** | `Node#name` | `resources/airflow.rb` |  |
| 454 | `Native` | `Node#setpointManagers` | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel returns a vector that is not iterable from Ruby; the EPModel resource branch finds scheduled setpoint managers by their target node. The helper is intentionally narrower than the general getter, so a class-level override would change its semantics. |
| 455 | **Yes** | `OptionalAirLoopHVAC#get` | `resources/airflow.rb` |  |
| 456 | **Yes** | `OptionalAirLoopHVACUnitarySystem#get` | `resources/airflow.rb` |  |
| 457 | **Yes** | `OptionalAirLoopHVACUnitarySystem#is_initialized` | `resources/airflow.rb` |  |
| 458 | **Yes** | `OptionalBoilerHotWater#is_initialized` | `resources/output.rb` |  |
| 459 | **Yes** | `OptionalCoilCoolingDXMultiSpeed#is_initialized` | `resources/output.rb` |  |
| 460 | **Yes** | `OptionalCoilCoolingDXSingleSpeed#is_initialized` | `resources/output.rb` |  |
| 461 | **Yes** | `OptionalCoilCoolingWaterToAirHeatPumpEquationFit#is_initialized` | `resources/output.rb` |  |
| 462 | **Yes** | `OptionalCoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit#is_initialized` | `resources/output.rb` |  |
| 463 | **Yes** | `OptionalCoilHeatingDXMultiSpeed#is_initialized` | `resources/output.rb` |  |
| 464 | **Yes** | `OptionalCoilHeatingDXSingleSpeed#is_initialized` | `resources/output.rb` |  |
| 465 | **Yes** | `OptionalCoilHeatingElectric#is_initialized` | `resources/output.rb` |  |
| 466 | **Yes** | `OptionalCoilHeatingElectricMultiStage#is_initialized` | `resources/output.rb` |  |
| 467 | **Yes** | `OptionalCoilHeatingGas#get` | `resources/output.rb` |  |
| 468 | **Yes** | `OptionalCoilHeatingGas#is_initialized` | `resources/output.rb` |  |
| 469 | **Yes** | `OptionalCoilHeatingWaterToAirHeatPumpEquationFit#is_initialized` | `resources/output.rb` |  |
| 470 | **Yes** | `OptionalCoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit#is_initialized` | `resources/output.rb` |  |
| 471 | **Yes** | `OptionalCoilWaterHeatingAirToWaterHeatPumpWrapped#is_initialized` | `resources/output.rb` |  |
| 472 | **Yes** | `OptionalCoilWaterHeatingDesuperheater#is_initialized` | `resources/output.rb` |  |
| 473 | **Yes** | `OptionalElectricEquipment#get` | `resources/output.rb` |  |
| 474 | **Yes** | `OptionalElectricEquipment#is_initialized` | `resources/output.rb` |  |
| 475 | **Yes** | `OptionalElectricLoadCenterInverterPVWatts#is_initialized` | `resources/output.rb` |  |
| 476 | **Yes** | `OptionalElectricLoadCenterStorageLiIonNMCBattery#is_initialized` | `resources/output.rb` |  |
| 477 | **Yes** | `OptionalEnergyManagementSystemOutputVariable#get` | `resources/output.rb` |  |
| 478 | **Yes** | `OptionalEnergyManagementSystemOutputVariable#is_initialized` | `resources/output.rb`, `resources/waterheater.rb`, `ReportSimulationOutput/measure.rb` |  |
| 479 | **Yes** | `OptionalEvaporativeCoolerDirectResearchSpecial#is_initialized` | `resources/output.rb` |  |
| 480 | **Yes** | `OptionalFanSystemModel#get` | `resources/airflow.rb` |  |
| 481 | **Yes** | `OptionalFanSystemModel#is_initialized` | `resources/airflow.rb`, `resources/output.rb` |  |
| 482 | **Yes** | `OptionalFoundationKiva#get` | `resources/geometry.rb` |  |
| 483 | **Yes** | `OptionalGeneratorMicroTurbine#is_initialized` | `resources/output.rb` |  |
| 484 | **Yes** | `OptionalGeneratorPVWatts#is_initialized` | `resources/output.rb` |  |
| 485 | **Yes** | `OptionalHVACComponent#get` | `resources/airflow.rb` |  |
| 486 | **Yes** | `OptionalHVACComponent#is_initialized` | `resources/airflow.rb` |  |
| 487 | **Yes** | `OptionalLights#get` | `resources/output.rb` |  |
| 488 | **Yes** | `OptionalLights#is_initialized` | `resources/output.rb` |  |
| 489 | **Yes** | `OptionalModel#get` | `ReportSimulationOutput/measure.rb`, `ReportUtilityBills/measure.rb` |  |
| 490 | **Yes** | `OptionalNode#get` | `resources/airflow.rb` |  |
| 491 | **Yes** | `OptionalOtherEquipment#get` | `resources/output.rb` |  |
| 492 | **Yes** | `OptionalOtherEquipment#is_initialized` | `resources/output.rb` |  |
| 493 | **Yes** | `OptionalPumpConstantSpeed#is_initialized` | `resources/output.rb` |  |
| 494 | **Yes** | `OptionalSchedule#get` | `resources/constructions.rb` |  |
| 495 | **Yes** | `OptionalSchedule#is_initialized` | `resources/waterheater.rb` |  |
| 496 | **Yes** | `OptionalScheduleConstant#is_initialized` | `resources/schedules.rb` |  |
| 497 | **Yes** | `OptionalScheduleRuleset#get` | `resources/constructions.rb` |  |
| 498 | **Yes** | `OptionalScheduleRuleset#is_initialized` | `resources/constructions.rb` |  |
| 499 | **Yes** | `OptionalSpace#get` | `resources/airflow.rb`, `resources/output.rb` |  |
| 500 | **Yes** | `OptionalSpace#is_initialized` | `resources/output.rb` |  |
| 501 | **Yes** | `OptionalSurface#get` | `resources/geometry.rb` |  |
| 502 | **Yes** | `OptionalSurface#is_initialized` | `resources/constructions.rb` |  |
| 503 | **Yes** | `OptionalSurface.new` | `resources/epmodel.rb` | Empty optional returned by the InternalMass compatibility façade. |
| 504 | **Yes** | `OptionalThermalZone#get` | `resources/geometry.rb`, `resources/hvac.rb` |  |
| 505 | **Yes** | `OptionalThermostatSetpointDualSetpoint#get` | `resources/constructions.rb` |  |
| 506 | **Yes** | `OptionalThermostatSetpointDualSetpoint#is_initialized` | `resources/constructions.rb` |  |
| 507 | **Yes** | `OptionalWaterHeaterMixed#get` | `resources/output.rb` |  |
| 508 | **Yes** | `OptionalWaterHeaterMixed#is_initialized` | `resources/output.rb` |  |
| 509 | **Yes** | `OptionalWaterHeaterStratified#is_initialized` | `resources/output.rb` |  |
| 510 | **Yes** | `OptionalWaterUseConnections#is_initialized` | `resources/output.rb` |  |
| 511 | **Yes** | `OptionalWaterUseEquipment#get` | `resources/output.rb` |  |
| 512 | **Yes** | `OptionalWaterUseEquipment#is_initialized` | `resources/output.rb` |  |
| 513 | **Yes** | `OptionalZoneHVACBaseboardConvectiveElectric#is_initialized` | `resources/output.rb` |  |
| 514 | **Yes** | `OptionalZoneHVACBaseboardConvectiveWater#is_initialized` | `resources/output.rb` |  |
| 515 | **Yes** | `OptionalZoneHVACDehumidifierDX#is_initialized` | `resources/output.rb` |  |
| 516 | `Native` | `OSRunner#setLastEpwFilePath(path)` | `measure.rb`, `resources/epmodel.rb` | The OpenStudio 4.0 workflow resolves the weather file only at initialization (OSW `weather_file` or seed model) and runs EnergyPlus on `<run dir>/in.epw`; unlike 3.x, it ignores a weather file set by a model measure, so OSW runs failed with "no weather file found". When running under an OSW, the shim also copies the EPW to the workflow run directory as `in.epw`. Remaining work: the 4.0 workflow should pick up `runner.lastEpwFilePath` after model measures. |
| 517 | **Yes** | `OtherEquipment#definition` | tests | Used by unit tests. Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 518 | **Yes** | `OtherEquipment#endUseSubcategory` | `resources/output.rb`, `resources/waterheater.rb` |  |
| 519 | **Yes** | `OtherEquipment#fuelType` | `resources/output.rb` |  |
| 520 | **Yes** | `OtherEquipment#multiplier` | tests | Used by unit tests. Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 521 | **Yes** | `OtherEquipment#name` | `resources/airflow.rb`, `resources/hvac.rb` |  |
| 522 | **Yes** | `OtherEquipment#otherEquipmentDefinition` | tests | Used by unit tests. Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 523 | **Yes** | `OtherEquipment#schedule` | tests | Used by unit tests. Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 524 | **Yes** | `OtherEquipment#setEndUseSubcategory` | `resources/model.rb` |  |
| 525 | **Yes** | `OtherEquipment#setFuelType` | `resources/model.rb` |  |
| 526 | **Yes** | `OtherEquipment#setName` | `resources/model.rb` |  |
| 527 | `Native` | `OtherEquipment#setSchedule(schedule)` | `resources/model.rb`, `resources/epmodel.rb` | Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. The instance constructor creates default schedules that the native setter leaves in the model once replaced; shim removes them once unused. |
| 528 | **Yes** | `OtherEquipment#setSpace(space)` | `resources/model.rb` | Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 529 | **Yes** | `OtherEquipment#space` | `resources/output.rb` | Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 530 |  | `OtherEquipment.new(definition)` | `resources/model.rb`, `resources/epmodel.rb` | EPModel `OtherEquipment` is the combined EnergyPlus object, whose constructor takes a model; shim returns `OtherEquipmentInstance.new(definition)` (EnergyPlus `OtherEquipment:Instance`). |
| 531 | **Yes** | `OtherEquipmentDefinition#setDesignLevel` | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 532 | **Yes** | `OtherEquipmentDefinition#setFractionLatent` | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 533 | **Yes** | `OtherEquipmentDefinition#setFractionLost` | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 534 | **Yes** | `OtherEquipmentDefinition#setFractionRadiant` | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 535 | **Yes** | `OtherEquipmentDefinition#setName` | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 536 | **Yes** | `OtherEquipmentDefinition.new(model)` | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 537 | **Yes** | `OutputControlFiles#setOutputAUDIT` | `resources/output.rb` |  |
| 538 | **Yes** | `OutputControlFiles#setOutputBND` | `resources/output.rb` |  |
| 539 | **Yes** | `OutputControlFiles#setOutputCSV` | `resources/output.rb` |  |
| 540 | **Yes** | `OutputControlFiles#setOutputEIO` | `resources/output.rb` |  |
| 541 | **Yes** | `OutputControlFiles#setOutputESO` | `resources/output.rb` |  |
| 542 | **Yes** | `OutputControlFiles#setOutputMDD` | `resources/output.rb` |  |
| 543 | **Yes** | `OutputControlFiles#setOutputMTD` | `resources/output.rb` |  |
| 544 | **Yes** | `OutputControlFiles#setOutputMTR` | `resources/output.rb` |  |
| 545 | **Yes** | `OutputControlFiles#setOutputPerfLog` | `resources/output.rb` |  |
| 546 | **Yes** | `OutputControlFiles#setOutputRDD` | `resources/output.rb` |  |
| 547 | **Yes** | `OutputControlFiles#setOutputSHD` | `resources/output.rb` |  |
| 548 | `Native` | `OutputControlFiles#setOutputSQLite` | `resources/output.rb` | Native setter, but EnergyPlus writes an empty `eplusout.sql` unless [Direct IDF Export Normalization](#direct-idf-export-normalization) adds the `Output:SQLite` object the legacy ForwardTranslator adds. |
| 549 | `Native` | `OutputControlFiles#setOutputTabular` | `resources/output.rb` | Native setter, but EPModel export doesn't add the `AllSummary` reports and HTML table style the legacy ForwardTranslator adds by default; [Direct IDF Export Normalization](#direct-idf-export-normalization) adds them when missing. |
| 550 | **Yes** | `OutputControlReportingTolerances#setToleranceforTimeCoolingSetpointNotMet` | `resources/output.rb` |  |
| 551 | **Yes** | `OutputControlReportingTolerances#setToleranceforTimeHeatingSetpointNotMet` | `resources/output.rb` |  |
| 552 |  | `OutputDiagnostics#addKey(key)` | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. EPModel exposes no OutputDiagnostics methods; shim appends a `Key` extensible group, skipping duplicates like OpenStudio 3.x. |
| 553 | **Yes** | `OutputJSON#setOptionType` | `resources/output.rb` |  |
| 554 | **Yes** | `OutputJSON#setOutputJSON` | `resources/output.rb` |  |
| 555 | **Yes** | `OutputJSON#setOutputMessagePack` | `resources/output.rb` |  |
| 556 |  | `OutputMeter#name` | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 557 |  | `OutputMeter#reportingFrequency` | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 558 |  | `OutputMeter#setName` | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 559 |  | `OutputMeter#setReportingFrequency` | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 560 |  | `OutputMeter.new(model)` | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 561 |  | `OutputTableMonthly#addMonthlyVariableGroup` | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| 562 | **Yes** | `OutputTableMonthly#digitsAfterDecimal` | `resources/model.rb` |  |
| 563 |  | `OutputTableMonthly#getMonthlyVariableGroup` | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| 564 | **Yes** | `OutputTableMonthly#name` | `resources/model.rb` |  |
| 565 |  | `OutputTableMonthly#numberofMonthlyVariableGroups` | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| 566 | **Yes** | `OutputTableMonthly#setDigitsAfterDecimal` | `resources/model.rb` |  |
| 567 | **Yes** | `OutputTableMonthly#setName` | `resources/model.rb` |  |
| 568 | **Yes** | `OutputTableMonthly.new` | `resources/model.rb` |  |
| 569 | **Yes** | `OutputVariable#keyValue` | `resources/model.rb` |  |
| 570 | **Yes** | `OutputVariable#setKeyValue` | `resources/model.rb` |  |
| 571 | **Yes** | `OutputVariable#setReportingFrequency` | `resources/model.rb` |  |
| 572 | **Yes** | `OutputVariable#variableName` | `resources/model.rb` |  |
| 573 | **Yes** | `OutputVariable.new` | `resources/model.rb` |  |
| 574 | **Yes** | `OutsideSurfaceConvectionAlgorithm#setAlgorithm` | `resources/simcontrols.rb` |  |
| 575 | **Yes** | `People#activityLevelSchedule` | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 576 | **Yes** | `People#definition` | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 577 | **Yes** | `People#multiplier` | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 578 | **Yes** | `People#numberOfPeople` | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 579 | **Yes** | `People#numberofPeopleSchedule` | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 580 | **Yes** | `People#peopleDefinition` | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 581 | `Native` | `People#setActivityLevelSchedule(schedule)` | `resources/internal_gains.rb`, `resources/epmodel.rb` | Native on `PeopleInstance`, which `People.new(definition)` returns. Shim supplies the legacy `ActivityLevel` type limits, reused by name, when the schedule has none (the native setter adds a new, suffixed limits object for each schedule; needed for detailed `ScheduleFile` schedules created without limits), then removes the default schedules the instance constructor created once unused. |
| 582 | **Yes** | `People#setName` | `resources/internal_gains.rb` |  |
| 583 | `Native` | `People#setNumberofPeopleSchedule(schedule)` | `resources/internal_gains.rb`, `resources/epmodel.rb` | Native on `PeopleInstance`, which `People.new(definition)` returns. Shim supplies the legacy `Fractional` type limits, reused by name, when the schedule has none (the native setter adds a new, suffixed limits object for each schedule; needed for detailed `ScheduleFile` schedules created without limits), then removes the default schedules the instance constructor created once unused. |
| 584 | **Yes** | `People#setSpace` | `resources/model.rb`, `resources/internal_gains.rb` | Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 585 | **Yes** | `People#space` | `resources/output.rb` | Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 586 |  | `People.new(definition)` | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | EPModel `People` is the combined EnergyPlus object, whose constructor takes a model; shim returns `PeopleInstance.new(definition)` (EnergyPlus `People:Instance`). |
| 587 | **Yes** | `PeopleDefinition#sensibleHeatFraction` | tests | Used by unit tests. Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 588 | **Yes** | `PeopleDefinition#setCarbonDioxideGenerationRate` | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 589 | **Yes** | `PeopleDefinition#setEnableASHRAE55ComfortWarnings` | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 590 | **Yes** | `PeopleDefinition#setFractionRadiant` | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 591 | `Native` | `PeopleDefinition#setMeanRadiantTemperatureCalculationType(value)` | `resources/internal_gains.rb`, `resources/epmodel.rb` | Shim maps the legacy OpenStudio `ZoneAveraged` value to `EnclosureAveraged`; the native setter writes `ZoneAveraged`, which EnergyPlus 26.2 rejects. |
| 592 | **Yes** | `PeopleDefinition#setName` | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 593 | **Yes** | `PeopleDefinition#setNumberofPeople` | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 594 | **Yes** | `PeopleDefinition#setSensibleHeatFraction` | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 595 | **Yes** | `PeopleDefinition.new(model)` | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 596 | **Yes** | `PipeAdiabatic#addToNode` | `resources/waterheater.rb` |  |
| 597 | **Yes** | `PipeAdiabatic.new` | `resources/model.rb` |  |
| 598 | `Native` | `PlantLoop#addAvailabilityManager(availability_manager)` | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel SDK gap: only `AvailabilityManagerNightCycle` derives from `AvailabilityManager`, so the native method rejects other types (e.g., `AvailabilityManagerDifferentialThermostat`). Shim appends them to the loop's `AvailabilityManagerAssignmentList` by object type and name. |
| 599 | `Native` | `PlantLoop#addDemandBranchForComponent` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores a water baseboard's coil as a transient child (see `ZoneHVACBaseboardConvectiveWater#heatingCoil`), so the coil can only be added to the loop after the baseboard is attached to the zone. The EPModel branch (`add_baseboard_coil_to_plant_loop`) does that; the OpenStudio 3.12 branch adds the coil to the loop before creating the baseboard. |
| 600 | **Yes** | `PlantLoop#addSupplyBranchForComponent` | `resources/waterheater.rb` |  |
| 601 |  | `PlantLoop#clone(model)` | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel's `Loop::clone` currently returns an empty Catchall object. The indirect-DHW path rebuilds a dedicated boiler loop in the EPModel compatibility layer by copying loop/sizing settings and recreating boiler-side components; general loop cloning remains an SDK gap. |
| 602 | `Native` | `PlantLoop#fluidType` | tests, `resources/epmodel.rb` | After the `setGlycolFluidType` shim the native getter returns `UserDefinedFluidType`; shim reports the referenced `FluidProperties:GlycolConcentration` glycol type (e.g., `PropyleneGlycol`) as 3.12 does. |
| 603 | **Yes** | `PlantLoop#setFluidType` | `resources/model.rb` | Used for non-glycol loops by both builds; glycol loops use `PlantLoop#setGlycolFluidType` under EPModel. |
| 604 | `Native` | `PlantLoop#setGlycolConcentration` | `resources/model.rb`, `resources/epmodel.rb` | EPModel's native implementation does not successfully preserve the legacy concentration on the EnergyPlus PlantLoop. The EPModel path instead uses `setGlycolFluidType` to create glycol property objects and set `UserDefinedFluidType`, preserving the requested concentration. |
| 605 |  | `PlantLoop#setGlycolFluidType(glycol_type, concentration)` | `resources/model.rb`, `resources/epmodel.rb` | Compatibility helper creates `FluidProperties:GlycolConcentration` and `FluidProperties:Name` and links the PlantLoop to them. The 3.12 path retains its native fluid type and concentration setters. |
| 606 | **Yes** | `PlantLoop#setLoadDistributionScheme(scheme)` | `resources/epmodel.rb` | Copies the source loop's setting when rebuilding the dedicated indirect-DHW loop. See [Direct IDF Export Normalization](#direct-idf-export-normalization) for space-heating boiler loops. |
| 607 | **Yes** | `PlantLoop#setMaximumLoopFlowRate` | `resources/model.rb` |  |
| 608 | **Yes** | `PlantLoop#setName` | `resources/model.rb` |  |
| 609 | **Yes** | `PlantLoop#setPlantLoopVolume` | `resources/model.rb` |  |
| 610 | **Yes** | `PlantLoop#sizingPlant` | `resources/waterheater.rb` |  |
| 611 | **Yes** | `PlantLoop#supplyInletNode` | `resources/waterheater.rb` |  |
| 612 | **Yes** | `PlantLoop#supplyOutletNode` | `resources/waterheater.rb` |  |
| 613 | `Native` | `PlantLoop.new` | `resources/model.rb` | Native constructor, but EPModel export doesn't synthesize the operation schemes, demand-side endpoint branches, and boiler load distribution the legacy ForwardTranslator does; [Direct IDF Export Normalization](#direct-idf-export-normalization) adds them. |
| 614 | **Yes** | `PumpVariableSpeed#addToNode` | `resources/waterheater.rb` |  |
| 615 | **Yes** | `PumpVariableSpeed#setCoefficient1ofthePartLoadPerformanceCurve` | `resources/model.rb` |  |
| 616 | **Yes** | `PumpVariableSpeed#setCoefficient2ofthePartLoadPerformanceCurve` | `resources/model.rb` |  |
| 617 | **Yes** | `PumpVariableSpeed#setCoefficient3ofthePartLoadPerformanceCurve` | `resources/model.rb` |  |
| 618 | **Yes** | `PumpVariableSpeed#setCoefficient4ofthePartLoadPerformanceCurve` | `resources/model.rb` |  |
| 619 | **Yes** | `PumpVariableSpeed#setFractionofMotorInefficienciestoFluidStream` | `resources/model.rb` |  |
| 620 | **Yes** | `PumpVariableSpeed#setMinimumFlowRate` | `resources/model.rb` |  |
| 621 | **Yes** | `PumpVariableSpeed#setMotorEfficiency` | `resources/model.rb` |  |
| 622 | **Yes** | `PumpVariableSpeed#setName` | `resources/model.rb` |  |
| 623 | **Yes** | `PumpVariableSpeed#setPumpControlType` | `resources/model.rb` |  |
| 624 | **Yes** | `PumpVariableSpeed#setRatedFlowRate` | `resources/model.rb` |  |
| 625 | **Yes** | `PumpVariableSpeed#setRatedPowerConsumption` | `resources/model.rb` |  |
| 626 | **Yes** | `PumpVariableSpeed#setRatedPumpHead` | `resources/model.rb` |  |
| 627 | **Yes** | `PumpVariableSpeed.new` | `resources/model.rb` |  |
| 628 | **Yes** | `RunPeriod#getInt` | tests | Used by `test_epmodel.rb` to check the RunPeriod Begin/End Year written by `YearDescription#setCalendarYear`. |
| 629 | **Yes** | `RunPeriod#iddObject` | tests | Used by `test_epmodel.rb` to look up RunPeriod year field indices. |
| 630 | **Yes** | `RunPeriod#setBeginDayOfMonth` | `resources/simcontrols.rb` |  |
| 631 | **Yes** | `RunPeriod#setBeginMonth` | `resources/simcontrols.rb` |  |
| 632 | **Yes** | `RunPeriod#setEndDayOfMonth` | `resources/simcontrols.rb` |  |
| 633 | **Yes** | `RunPeriod#setEndMonth` | `resources/simcontrols.rb` |  |
| 634 | **Yes** | `RunPeriodControlDaylightSavingTime#endDate` | tests | Native; returns an `OpenStudio::Date` in the model's calendar year. Tests look the object up via `OpenStudio::Model::RunPeriodControlDaylightSavingTime.iddObjectType` rather than the `OS:` IDD name. |
| 635 | **Yes** | `RunPeriodControlDaylightSavingTime#setEndDate` | `resources/location.rb` |  |
| 636 | **Yes** | `RunPeriodControlDaylightSavingTime#setStartDate` | `resources/location.rb` |  |
| 637 | **Yes** | `RunPeriodControlDaylightSavingTime#startDate` | tests | Native; returns an `OpenStudio::Date` in the model's calendar year. Tests look the object up via `OpenStudio::Model::RunPeriodControlDaylightSavingTime.iddObjectType` rather than the `OS:` IDD name. |
| 638 | **Yes** | `Schedule#name` | `measure.rb` |  |
| 639 | **Yes** | `Schedule#remove` | `resources/waterheater.rb` |  |
| 640 | **Yes** | `Schedule#to_ScheduleRuleset` | `resources/constructions.rb` |  |
| 641 | **Yes** | `ScheduleConstant#name` | `resources/hotwater_appliances.rb` |  |
| 642 | **Yes** | `ScheduleConstant#setName` | `resources/model.rb` |  |
| 643 | **Yes** | `ScheduleConstant#setScheduleTypeLimits` | `resources/model.rb` |  |
| 644 | **Yes** | `ScheduleConstant#setValue` | `resources/model.rb` |  |
| 645 | **Yes** | `ScheduleConstant.new(model)` | `resources/model.rb` |  |
| 646 | **Yes** | `ScheduleDay#addValue` | `resources/model.rb` |  |
| 647 | **Yes** | `ScheduleDay#setName` | `resources/model.rb` |  |
| 648 | **Yes** | `ScheduleDay#times` | `resources/schedules.rb` |  |
| 649 | **Yes** | `ScheduleDay#values` | `resources/constructions.rb` |  |
| 650 | `Native` | `ScheduleFile#setTranslateFileWithRelativePath` | `resources/model.rb` | Deprecated no-op as of 4.0.0 (Schedule:File is no longer translated) that logs a deprecation message per schedule, so `add_schedule_file` calls it only when `Version::UseEPModel` is false. The `ScheduleFile.new` shim keeps the relative file name instead. |
| 651 | `Native` | `ScheduleFile.new(model, file_path)` | `resources/model.rb`, `resources/epmodel.rb` | Native constructor (from [OpenStudio#5640](https://github.com/NatLabRockies/OpenStudio/pull/5640)) raises unless it can find `file_path` directly. Constructor shim resolves a relative name through the native `Model#workflowJSON`'s `findFile`, matching OpenStudio 3.12, then restores the relative name with `setFileName` (which does not check existence) so the IDF references the CSV relative to the run directory, as the legacy ForwardTranslator does with `setTranslateFileWithRelativePath(true)`. Until #5640 is in every 4.0 build tested (e.g., the `os-4.0-dev-ems` build lacks it), the shim falls back to `ScheduleFile.new(model)` and adds `fileName`/`setFileName`, which write the `File Name` field. |
| 652 | **Yes** | `ScheduleRule#daySchedule` | `resources/model.rb` |  |
| 653 | **Yes** | `ScheduleRule#endDate` | tests | Native; returns the date in the model's calendar year. |
| 654 | **Yes** | `ScheduleRule#setApplyFriday` | `resources/model.rb` |  |
| 655 | **Yes** | `ScheduleRule#setApplyMonday` | `resources/model.rb` |  |
| 656 | **Yes** | `ScheduleRule#setApplySaturday` | `resources/model.rb` |  |
| 657 | **Yes** | `ScheduleRule#setApplySunday` | `resources/model.rb` |  |
| 658 | **Yes** | `ScheduleRule#setApplyThursday` | `resources/model.rb` |  |
| 659 | **Yes** | `ScheduleRule#setApplyTuesday` | `resources/model.rb` |  |
| 660 | **Yes** | `ScheduleRule#setApplyWednesday` | `resources/model.rb` |  |
| 661 | **Yes** | `ScheduleRule#setEndDate` | `resources/model.rb`, `resources/schedules.rb` |  |
| 662 | **Yes** | `ScheduleRule#setName` | `resources/model.rb` |  |
| 663 | **Yes** | `ScheduleRule#setStartDate` | `resources/model.rb` |  |
| 664 | **Yes** | `ScheduleRule#startDate` | tests | Native; returns the date in the model's calendar year. |
| 665 | `Native` | `ScheduleRule.new(schedule)` | `resources/model.rb`, `resources/epmodel.rb` | Native constructor doesn't give the new rule's day schedule the ruleset's type limits; constructor shim assigns them when the ruleset has limits. |
| 666 | **Yes** | `ScheduleRuleset#defaultDaySchedule` | `resources/model.rb` |  |
| 667 | **Yes** | `ScheduleRuleset#getActiveRuleIndices` | `resources/schedules.rb` |  |
| 668 | **Yes** | `ScheduleRuleset#getDaySchedule(date)` | `resources/constructions.rb` | EPModel provides a single-date getter; OpenStudio 3.12 uses a date-range getter returning a collection. The resource branch keeps the API shapes explicit instead of adding a partial range-method override. |
| 669 | **Yes** | `ScheduleRuleset#getDaySchedules(start_date, end_date)` | `resources/constructions.rb` | Called only by the OpenStudio 3.12 branch; the EPModel branch uses `getDaySchedule(date)`. The native EPModel range getter returns the same day schedule (verified inside and outside a rule's date range), so the switch could be removed. |
| 670 | **Yes** | `ScheduleRuleset#name` | `resources/model.rb` |  |
| 671 | `Native` | `ScheduleRuleset#scheduleRules` | tests, `resources/epmodel.rb` | EPModel returns a `ScheduleRuleVector`; shim returns an Array like OpenStudio 3.12 (callers subtract rule lists). |
| 672 | **Yes** | `ScheduleRuleset#setName` | `resources/model.rb` |  |
| 673 | `Native` | `ScheduleRuleset#setScheduleTypeLimits` | `resources/model.rb`, `resources/epmodel.rb` | Shim propagates type limits to the default, special, and rule day schedules; native EPModel only updates the ruleset. |
| 674 | **Yes** | `ScheduleRuleset.new(model)` | `resources/model.rb` |  |
| 675 | **Yes** | `ScheduleTypeLimits#name` | `resources/model.rb` |  |
| 676 | **Yes** | `ScheduleTypeLimits#setLowerLimitValue` | `resources/model.rb` |  |
| 677 | **Yes** | `ScheduleTypeLimits#setName` | `resources/model.rb` |  |
| 678 | **Yes** | `ScheduleTypeLimits#setNumericType` | `resources/model.rb` |  |
| 679 | **Yes** | `ScheduleTypeLimits#setUpperLimitValue` | `resources/model.rb` |  |
| 680 | **Yes** | `ScheduleTypeLimits.new(model)` | `resources/model.rb` |  |
| 681 | `Native` | `SetpointManagerFollowGroundTemperature#addToNode(node)` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel's native method rejects the plant supply outlet node; the shim first tries the native method, then assigns that node directly for this specific case. |
| 682 | **Yes** | `SetpointManagerScheduled#addToNode` | `resources/waterheater.rb` |  |
| 683 | **Yes** | `SetpointManagerScheduled#setSchedule(schedule)` | `resources/epmodel.rb` | Constructor compatibility shim assigns the schedule after creating the model-only object. |
| 684 |  | `SetpointManagerScheduled.new(model, schedule)` | `resources/waterheater.rb`, `resources/hvac.rb`, `resources/epmodel.rb` | EPModel constructor shim creates the manager with `model`, then calls `setSchedule(schedule)`; OpenStudio 3.12 uses the native overload. |
| 685 |  | `ShadingSurface#additionalProperties` | `resources/geometry.rb`, `resources/epmodel.rb` | Shim reads neighbor azimuth and distance from process-local metadata. |
| 686 |  | `ShadingSurface#setVertices(vertices)` | `resources/geometry.rb`, `resources/epmodel.rb` | Shim rewrites vertex extensible groups after transformation. |
| 687 |  | `ShadingSurface#vertices` | `resources/geometry.rb`, `resources/epmodel.rb` | Shim reads vertex extensible groups. |
| 688 |  | `ShadingSurface.new(vertices, model)` | `resources/geometry.rb`, `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel has no ShadingSurface/ShadingSurfaceGroup and EnergyPlus has no shading group object; shim creates a `Shading:Building:Detailed` object (as the legacy ForwardTranslator does for building shading groups) and returns a façade with `name`, `setName`, `setShadingSurfaceGroup`, `vertices`, `setVertices`, and `additionalProperties`. |
| 689 |  | `ShadingSurfaceGroup#name` | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the process-local group name. |
| 690 |  | `ShadingSurfaceGroup#shadingSurfaces` | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the shading objects whose group id feature matches this group. |
| 691 |  | `ShadingSurfaceGroup#space` | `resources/geometry.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Returns the space recorded by the `SubSurface#addOverhang` shim (remapped to the copied space by the `Model#addObjects` shim), or an empty optional for building shading groups. |
| 692 |  | `ShadingSurfaceGroup.new(model)` | `resources/geometry.rb`, `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel has no ShadingSurface/ShadingSurfaceGroup and EnergyPlus has no shading group object; shim returns a process-local group (name and id); surfaces store the group id as a feature, which the `Model#addObjects` shim copies. |
| 693 | **Yes** | `ShadowCalculation#setMaximumFiguresInShadowOverlapCalculations` | `resources/simcontrols.rb` |  |
| 694 | **Yes** | `ShadowCalculation#setShadingCalculationUpdateFrequency` | `resources/simcontrols.rb` |  |
| 695 | **Yes** | `SimpleGlazing#name` | `resources/model.rb` |  |
| 696 | **Yes** | `SimpleGlazing#setName` | `resources/model.rb` |  |
| 697 | **Yes** | `SimpleGlazing#setSolarHeatGainCoefficient` | `resources/model.rb` |  |
| 698 | **Yes** | `SimpleGlazing#setUFactor` | `resources/model.rb` |  |
| 699 | **Yes** | `SimpleGlazing#solarHeatGainCoefficient` | `resources/model.rb` |  |
| 700 | **Yes** | `SimpleGlazing#uFactor` | `resources/model.rb` |  |
| 701 | **Yes** | `SimpleGlazing.new(model)` | `resources/model.rb` |  |
| 702 | **Yes** | `SimulationControl#setRunSimulationforSizingPeriods` | `resources/simcontrols.rb` |  |
| 703 | **Yes** | `Site#setElevation` | `resources/location.rb` |  |
| 704 | **Yes** | `Site#setKeepSiteLocationInformation` | `resources/location.rb` |  |
| 705 | **Yes** | `Site#setLatitude` | `resources/location.rb` |  |
| 706 | **Yes** | `Site#setLongitude` | `resources/location.rb` |  |
| 707 | **Yes** | `Site#setName` | `resources/location.rb` |  |
| 708 | **Yes** | `Site#setTerrain` | `resources/airflow.rb` |  |
| 709 | **Yes** | `Site#setTimeZone` | `resources/location.rb` |  |
| 710 |  | `SiteGroundTemperatureDeep#resetAllMonths` | `resources/location.rb`, `resources/epmodel.rb` | Shares the `SiteGroundTemperatureShallow` helpers. |
| 711 |  | `SiteGroundTemperatureDeep#setAllMonthlyTemperatures` | `resources/location.rb`, `resources/epmodel.rb` | Shares the `SiteGroundTemperatureShallow` helpers. |
| 712 |  | `SiteGroundTemperatureShallow#resetAllMonths` | `resources/location.rb` | Compatibility helper delegates to native monthly reset methods. |
| 713 |  | `SiteGroundTemperatureShallow#setAllMonthlyTemperatures` | `resources/location.rb` | Compatibility helper delegates to native monthly setters. |
| 714 | **Yes** | `SiteWaterMainsTemperature#setAnnualAverageOutdoorAirTemperature` | `resources/hotwater_appliances.rb` |  |
| 715 | **Yes** | `SiteWaterMainsTemperature#setCalculationMethod` | `resources/hotwater_appliances.rb` |  |
| 716 | **Yes** | `SiteWaterMainsTemperature#setMaximumDifferenceInMonthlyAverageOutdoorAirTemperatures` | `resources/hotwater_appliances.rb` |  |
| 717 | **Yes** | `SizingPlant#setDesignLoopExitTemperature` | `resources/waterheater.rb` |  |
| 718 | **Yes** | `SizingPlant#setLoopDesignTemperatureDifference` | `resources/waterheater.rb` |  |
| 719 |  | `SolarCollectorFlatPlateWater#setSurface` | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the `Surface Name` pointer (the surface can be a `ShadingSurface` façade). |
| 720 |  | `SolarCollectorIntegralCollectorStorage#setSolarCollectorPerformance` | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel ICS collectors neither create nor expose their `IntegralCollectorStorageParameters` object; the getter shim creates and links one when missing, and the setter writes the pointer. |
| 721 |  | `SolarCollectorIntegralCollectorStorage#setSurface` | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the `Surface Name` pointer (the surface can be a `ShadingSurface` façade). |
| 722 |  | `SolarCollectorIntegralCollectorStorage#solarCollectorPerformance` | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel ICS collectors neither create nor expose their `IntegralCollectorStorageParameters` object; the getter shim creates and links one when missing, and the setter writes the pointer. |
| 723 | `Native` | `Space#changeTransformation(transformation)` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native method returns false. Part of the [virtual space transformation](#recurring-terms). Shim keeps building-coordinate geometry unchanged by re-expressing the relative vertices in the new transformation. |
| 724 | `Native` | `Space#clone` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native method (inherited from `IdfObject`) copies only the Space and does not add it to the model. Shim clones the space with its surfaces and subsurfaces into the model, plus features and the virtual transformation; adjacent-surface references are not remapped. |
| 725 | **Yes** | `Space#floorArea` | `resources/constructions.rb` |  |
| 726 |  | `Space#multiplier` | tests, `resources/epmodel.rb` | Used by unit tests. Shim returns the thermal zone's multiplier, like OpenStudio 3.12. |
| 727 | **Yes** | `Space#name` | `resources/constructions.rb` |  |
| 728 | `Native` | `Space#remove` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native methods remove only the object; shims also remove children like OpenStudio 3.x (a space's surfaces and interior partitions, a surface's subsurfaces). |
| 729 | **Yes** | `Space#setName` | `resources/geometry.rb` |  |
| 730 |  | `Space#setPartofTotalFloorArea(false)` | `resources/geometry.rb` | Missing EPModel method (EnergyPlus Space has no such field); called only by the OpenStudio 3.12 branch for unconditioned spaces. Under EPModel those spaces count toward total floor area in EnergyPlus. Remaining work: shim it through the EnergyPlus Zone `Part of Total Floor Area` field. |
| 731 | **Yes** | `Space#setSpaceType(space_type)` | `BuildResidentialHPXML/resources/geometry.rb` | Native; EPModel SpaceType is a `SpaceList`. |
| 732 | **Yes** | `Space#setThermalZone` | `resources/geometry.rb` |  |
| 733 | `Native` | `Space#setTransformation(transformation)` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native setter returns false and the getter is always identity. Part of the [virtual space transformation](#recurring-terms). |
| 734 | **Yes** | `Space#setVolume` | `resources/geometry.rb` |  |
| 735 |  | `Space#setXOrigin` | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| 736 |  | `Space#setYOrigin` | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| 737 |  | `Space#setZOrigin` | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| 738 | **Yes** | `Space#spaceType` | `BuildResidentialHPXML/resources/geometry.rb` | Native; EPModel SpaceType is a `SpaceList`. |
| 739 | **Yes** | `Space#surfaces` | `resources/airflow.rb` |  |
| 740 | **Yes** | `Space#thermalZone` | `resources/constructions.rb`, `resources/geometry.rb`, `resources/hvac.rb` |  |
| 741 | `Native` | `Space#transformation` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native setter returns false and the getter is always identity. Part of the [virtual space transformation](#recurring-terms). |
| 742 |  | `Space#xOrigin` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| 743 |  | `Space#yOrigin` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| 744 |  | `Space#zOrigin` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| 745 | `Native` | `Space.fromFloorPrint(polygon, height, model)` | `resources/geometry.rb`, `resources/airflow.rb`, `resources/epmodel.rb` | EPModel default-names new surfaces `Building Surface Detailed N`; shims name them `Surface N` (lowest unused N) like OpenStudio 3.12. The names appear in EnergyPlus output variable keys (`ReportSimulationOutput` `test_timeseries_energyplus_output_variables`), including `createAdjacentSurface` `<name> Reversed` copies made before the original is renamed. |
| 746 | **Yes** | `Space.new(model)` | `resources/geometry.rb` |  |
| 747 | **Yes** | `SpaceInfiltrationDesignFlowRate#name` | `resources/airflow.rb` |  |
| 748 | **Yes** | `SpaceInfiltrationDesignFlowRate#setAirChangesperHour` | `resources/model.rb` |  |
| 749 | **Yes** | `SpaceInfiltrationDesignFlowRate#setConstantTermCoefficient` | `resources/model.rb` |  |
| 750 | **Yes** | `SpaceInfiltrationDesignFlowRate#setName` | `resources/model.rb` |  |
| 751 |  | `SpaceInfiltrationDesignFlowRate#setSchedule` | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims write the `Zone or ZoneList or Space or SpaceList Name` and `Schedule Name` object references. |
| 752 |  | `SpaceInfiltrationDesignFlowRate#setSpace` | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims write the `Zone or ZoneList or Space or SpaceList Name` and `Schedule Name` object references. |
| 753 | **Yes** | `SpaceInfiltrationDesignFlowRate#setTemperatureTermCoefficient` | `resources/model.rb` |  |
| 754 | **Yes** | `SpaceInfiltrationDesignFlowRate#setVelocitySquaredTermCoefficient` | `resources/model.rb` |  |
| 755 | **Yes** | `SpaceInfiltrationDesignFlowRate#setVelocityTermCoefficient` | `resources/model.rb` |  |
| 756 |  | `SpaceInfiltrationDesignFlowRate#space` | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shares the space-load `space` shim that resolves `Zone or ZoneList or Space or SpaceList Name`. |
| 757 | **Yes** | `SpaceInfiltrationDesignFlowRate.new` | `resources/model.rb` |  |
| 758 |  | `SpaceInfiltrationEffectiveLeakageArea#setSchedule(schedule)` | `resources/model.rb`, `resources/epmodel.rb` | Class-level shim writes the `Schedule Name` pointer. |
| 759 |  | `SpaceInfiltrationEffectiveLeakageArea#setSpace(space)` | `resources/model.rb`, `resources/epmodel.rb` | Class-level shim writes the space pointer to the `Zone or Space Name` field. |
| 760 | **Yes** | `SpaceInfiltrationEffectiveLeakageArea.new(model)` | `resources/model.rb` |  |
| 761 |  | `SpaceType#setStandardsSpaceType` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Shim keeps the standards space type as a process-local feature. |
| 762 |  | `SpaceType#standardsSpaceType` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Shim keeps the standards space type as a process-local feature. |
| 763 | **Yes** | `StandardOpaqueMaterial#conductivity` | `resources/model.rb` |  |
| 764 | **Yes** | `StandardOpaqueMaterial#density` | `resources/model.rb` |  |
| 765 | **Yes** | `StandardOpaqueMaterial#name` | `resources/model.rb` |  |
| 766 | **Yes** | `StandardOpaqueMaterial#roughness` | `resources/model.rb` |  |
| 767 | **Yes** | `StandardOpaqueMaterial#setConductivity` | `resources/model.rb` |  |
| 768 | **Yes** | `StandardOpaqueMaterial#setDensity` | `resources/model.rb` |  |
| 769 | **Yes** | `StandardOpaqueMaterial#setName` | `resources/model.rb` |  |
| 770 | **Yes** | `StandardOpaqueMaterial#setRoughness` | `resources/model.rb` |  |
| 771 | **Yes** | `StandardOpaqueMaterial#setSolarAbsorptance` | `resources/model.rb` |  |
| 772 | **Yes** | `StandardOpaqueMaterial#setSpecificHeat` | `resources/model.rb` |  |
| 773 | **Yes** | `StandardOpaqueMaterial#setThermalAbsorptance` | `resources/model.rb` |  |
| 774 | **Yes** | `StandardOpaqueMaterial#setThickness` | `resources/model.rb` |  |
| 775 | **Yes** | `StandardOpaqueMaterial#setVisibleAbsorptance` | `resources/model.rb` |  |
| 776 | **Yes** | `StandardOpaqueMaterial#solarAbsorptance` | `resources/model.rb` |  |
| 777 | **Yes** | `StandardOpaqueMaterial#specificHeat` | `resources/model.rb` |  |
| 778 | **Yes** | `StandardOpaqueMaterial#thermalAbsorptance` | `resources/model.rb` |  |
| 779 | **Yes** | `StandardOpaqueMaterial#thickness` | `resources/model.rb` |  |
| 780 | **Yes** | `StandardOpaqueMaterial.new(model)` | `resources/model.rb` |  |
| 781 |  | `SubSurface#addOverhang(depth, offset)` | `resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel APIs; shim ports the OpenStudio 3.12 algorithm, creating a `Shading:Zone:Detailed` object (base surface: the window's surface) in a process-local shading group that records the space and shaded subsurface. Space shading surfaces move with the virtual space transformation. |
| 782 | **Yes** | `SubSurface#setConstruction` | `resources/constructions.rb` |  |
| 783 | **Yes** | `SubSurface#setName` | `resources/geometry.rb` |  |
| 784 | **Yes** | `SubSurface#setSubSurfaceType` | `resources/geometry.rb` |  |
| 785 | **Yes** | `SubSurface#setSurface` | `resources/geometry.rb` |  |
| 786 | **Yes** | `SubSurface#setVertices` | `resources/geometry.rb` |  |
| 787 |  | `SubSurface#shadingSurfaceGroups` | `resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel APIs; shim ports the OpenStudio 3.12 algorithm, creating a `Shading:Zone:Detailed` object (base surface: the window's surface) in a process-local shading group that records the space and shaded subsurface. Space shading surfaces move with the virtual space transformation. |
| 788 | **Yes** | `SubSurface#subSurfaceType` | `resources/epmodel.rb` | Validates allowed types in the incident-solar multiplier constructor shim. |
| 789 | **Yes** | `SubSurface#vertices` | `resources/geometry.rb` |  |
| 790 | **Yes** | `SubSurface.new(vertices, model)` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/geometry.rb` | Native constructor applies the OpenStudio 3.x default type (`Skylight` or `FixedWindow` by tilt), which BuildResidentialHPXML relies on to identify skylights. |
| 791 | **Yes** | `SubSurfaceVector#each` | `resources/geometry.rb` |  |
| 792 |  | `SubSurfaceVector#to_ary` | `resources/epmodel.rb` | Converts the native vector to an Array for existing `Array#+` use in `geometry.rb`. |
| 793 |  | `SupplyAirflowRatioField.fromCoolingRatio(cooling_ratio)` | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the cooling ratio and leaves the heating ratio for that speed as `Autosize`. |
| 794 |  | `SupplyAirflowRatioField.new(heating_ratio, cooling_ratio)` | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the optional heating and cooling ratios for the unitary performance shim. |
| 795 | **Yes** | `Surface#<=>` | `resources/geometry.rb` |  |
| 796 | **Yes** | `Surface#adjacentFoundation` | `resources/constructions.rb`, `resources/geometry.rb`, tests |  |
| 797 | **Yes** | `Surface#adjacentSurface` | `resources/constructions.rb` |  |
| 798 | **Yes** | `Surface#construction` | `resources/constructions.rb` |  |
| 799 | **Yes** | `Surface#createAdjacentSurface` | `resources/geometry.rb`, `resources/model.rb` | Native method assigns the new surface the original's `reverseConstruction`. Unlike 3.12, the reverse doesn't follow later construction changes on the original surface. |
| 800 | **Yes** | `Surface#createSurfacePropertyExposedFoundationPerimeter` | `resources/constructions.rb` |  |
| 801 | `Native` | `Surface#netArea` | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Native `PlanarSurface#netArea` returns the gross area without subtracting subsurfaces; shim subtracts each subsurface's `multiplier * grossArea`, matching OpenStudio 3.x. |
| 802 | **Yes** | `Surface#outsideBoundaryCondition` | `resources/geometry.rb` |  |
| 803 | `Native` | `Surface#remove` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native methods remove only the object; shims also remove children like OpenStudio 3.x (a space's surfaces and interior partitions, a surface's subsurfaces). |
| 804 | **Yes** | `Surface#setAdjacentFoundation(foundation)` | `resources/constructions.rb` |  |
| 805 | **Yes** | `Surface#setConstruction` | `resources/constructions.rb` |  |
| 806 | **Yes** | `Surface#setName` | `resources/geometry.rb` |  |
| 807 | **Yes** | `Surface#setOutsideBoundaryCondition` | `resources/geometry.rb`, `resources/epmodel.rb` |  |
| 808 | **Yes** | `Surface#setSpace` | `resources/geometry.rb` |  |
| 809 | **Yes** | `Surface#setSunExposure` | `resources/geometry.rb` |  |
| 810 |  | `Surface#setSurfacePropertyOtherSideCoefficients(other_side_coefficients)` | `resources/geometry.rb`, `resources/epmodel.rb` | Class-level shim sets the `Outside Boundary Condition Object` pointer and the `OtherSideCoefficients` boundary condition. |
| 811 | `Native` | `Surface#setSurfaceType` | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | EPModel's IDD has no `RoofCeiling` key (only Floor, Wall, Ceiling, Roof) and rejects it; shim stores `RoofCeiling` as `Roof`, and the IDF export derives Roof or Ceiling from the boundary condition. |
| 812 | **Yes** | `Surface#setVertices` | `resources/geometry.rb` |  |
| 813 | **Yes** | `Surface#setWindExposure` | `resources/geometry.rb` |  |
| 814 |  | `Surface#splitSurfaceForSubSurfaces` | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel API; shim ports the OpenStudio 3.x C++ algorithm using `Transformation.alignFace`, `joinAll`, `intersect`, `getArea`, and `pointInPolygon`. Vertex lists of the split surfaces can start at a different vertex than OpenStudio 3.x (same polygons). |
| 815 | **Yes** | `Surface#subSurfaces` | `resources/geometry.rb` |  |
| 816 | `Native` | `Surface#surfaceType` | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | EPModel returns `Roof` or `Ceiling` (its IDD has no `RoofCeiling`); shim reports both as the legacy `RoofCeiling` type that resource code compares against. |
| 817 | **Yes** | `Surface#tilt` | `resources/constructions.rb` |  |
| 818 | **Yes** | `Surface#vertices` | `resources/geometry.rb` |  |
| 819 | `Native` | `Surface.new(vertices, model)` | `resources/geometry.rb`, `resources/airflow.rb`, `resources/epmodel.rb` | EPModel default-names new surfaces `Building Surface Detailed N`; shims name them `Surface N` (lowest unused N) like OpenStudio 3.12. The names appear in EnergyPlus output variable keys (`ReportSimulationOutput` `test_timeseries_energyplus_output_variables`), including `createAdjacentSurface` `<name> Reversed` copies made before the original is renamed. |
| 820 | **Yes** | `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1` | `resources/airflow.rb` |  |
| 821 | **Yes** | `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1Location` | `resources/airflow.rb` |  |
| 822 | **Yes** | `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1Type` | `resources/airflow.rb` |  |
| 823 |  | `SurfacePropertyConvectionCoefficients.new(surface)` | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets the `Surface Name` reference. |
| 824 | **Yes** | `SurfacePropertyExposedFoundationPerimeter#surface` | tests |  |
| 825 |  | `SurfacePropertyIncidentSolarMultiplier#incidentSolarMultiplierSchedule` | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the fields (returning the object, not an optional, like OpenStudio 3.12). |
| 826 | **Yes** | `SurfacePropertyIncidentSolarMultiplier#setIncidentSolarMultiplier` | `resources/epmodel.rb` | Sets the legacy constructor's default value of 1.0. |
| 827 |  | `SurfacePropertyIncidentSolarMultiplier#setIncidentSolarMultiplierSchedule` | `resources/constructions.rb`, `resources/epmodel.rb` | Compatibility shim writes the schedule reference. |
| 828 |  | `SurfacePropertyIncidentSolarMultiplier#setSubSurface` | `resources/epmodel.rb` | Compatibility shim writes the subsurface reference. |
| 829 |  | `SurfacePropertyIncidentSolarMultiplier#subSurface` | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the fields (returning the object, not an optional, like OpenStudio 3.12). |
| 830 |  | `SurfacePropertyIncidentSolarMultiplier.new(subsurface)` | `resources/constructions.rb` | Constructor overload supplied by the compatibility shim. |
| 831 | **Yes** | `SurfacePropertyIncidentSolarMultiplier.new(model)` | `resources/epmodel.rb` | Native constructor used by the subsurface overload. |
| 832 |  | `SurfacePropertyOtherSideCoefficients#setConstantTemperatureSchedule(schedule)` | `resources/geometry.rb`, `resources/epmodel.rb` | Class-level shim writes the `Constant Temperature Schedule Name` pointer. |
| 833 | **Yes** | `SurfacePropertyOtherSideCoefficients.new(model)` | `resources/geometry.rb` |  |
| 834 | **Yes** | `TableIndependentVariable#setExtrapolationMethod` | `resources/model.rb` |  |
| 835 | **Yes** | `TableIndependentVariable#setMaximumValue` | `resources/model.rb` |  |
| 836 | **Yes** | `TableIndependentVariable#setMinimumValue` | `resources/model.rb` |  |
| 837 | **Yes** | `TableIndependentVariable#setName` | `resources/model.rb` |  |
| 838 | **Yes** | `TableIndependentVariable#setValues` | `resources/model.rb` |  |
| 839 | **Yes** | `TableIndependentVariable.new` | `resources/model.rb` |  |
| 840 | **Yes** | `TableLookup#addIndependentVariable` | `resources/model.rb` |  |
| 841 | **Yes** | `TableLookup#independentVariables` | tests | Used by unit tests. Native; returns an Array of `TableIndependentVariable` (fixed by OpenStudio eee0232e8b, local `std::vector` instantiation). |
| 842 | **Yes** | `TableLookup#setMinimumOutput` | `resources/model.rb` |  |
| 843 | **Yes** | `TableLookup#setName` | `resources/model.rb` |  |
| 844 | **Yes** | `TableLookup#setOutputValues` | `resources/model.rb` |  |
| 845 | **Yes** | `TableLookup.new` | `resources/model.rb` |  |
| 846 |  | `ThermalZone#floorArea` | `ReportSimulationOutput/measure.rb`, `resources/epmodel.rb` | Shim sums the `floorArea` of spaces assigned to the zone, matching the legacy ThermalZone API. |
| 847 |  | `ThermalZone#isPlenum` | `resources/output.rb`, `resources/epmodel.rb` | Shim checks return and supply plenum objects for a matching ThermalZone reference. |
| 848 | **Yes** | `ThermalZone#name` | `resources/hvac.rb` |  |
| 849 | **Yes** | `ThermalZone#returnAirModelObjects` | `resources/airflow.rb` |  |
| 850 |  | `ThermalZone#sequentialCoolingFractionSchedule(equipment)` | tests, `resources/epmodel.rb` | Used by unit tests. Shim delegates to the zone's `ZoneHVACEquipmentList` getters. |
| 851 |  | `ThermalZone#sequentialHeatingFractionSchedule(equipment)` | tests, `resources/epmodel.rb` | Used by unit tests. Shim delegates to the zone's `ZoneHVACEquipmentList` getters. |
| 852 | **Yes** | `ThermalZone#setMultiplier` | `resources/geometry.rb` |  |
| 853 | **Yes** | `ThermalZone#setName` | `resources/geometry.rb` |  |
| 854 | **Yes** | `ThermalZone#setReturnPlenum` | `resources/airflow.rb` |  |
| 855 |  | `ThermalZone#setSequentialCoolingFractionSchedule(equipment, schedule)` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim resolves the zone's `ZoneHVACEquipmentConnections` and delegates to its native equipment-list setter. |
| 856 |  | `ThermalZone#setSequentialHeatingFractionSchedule(equipment, schedule)` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim resolves the zone's `ZoneHVACEquipmentConnections` and delegates to its native equipment-list setter. |
| 857 | **Yes** | `ThermalZone#setThermostatSetpointDualSetpoint` | `resources/hvac.rb` |  |
| 858 | **Yes** | `ThermalZone#setVolume` | `resources/geometry.rb` |  |
| 859 |  | `ThermalZone#spaces` | `resources/hvac.rb`, `resources/epmodel.rb` | Shim filters `Model#getSpaces` by the Space's typed ThermalZone reference. |
| 860 | **Yes** | `ThermalZone#thermostatSetpointDualSetpoint` | `resources/constructions.rb` |  |
| 861 |  | `ThermalZone#zoneMixing` | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shim selects `Model#getZoneMixings` whose receiving or source zone reference is this zone, matching OpenStudio 3.x. |
| 862 | **Yes** | `ThermalZone.new(model)` | `resources/geometry.rb` |  |
| 863 | **Yes** | `ThermostatSetpointDualSetpoint#coolingSetpointTemperatureSchedule` | `resources/constructions.rb` |  |
| 864 | **Yes** | `ThermostatSetpointDualSetpoint#heatingSetpointTemperatureSchedule` | `resources/constructions.rb` |  |
| 865 | `Native` | `ThermostatSetpointDualSetpoint#setCoolingSetpointTemperatureSchedule` | `resources/hvac.rb`, `resources/epmodel.rb` | Native setter infers type limits for the ruleset but not its day schedules; shim propagates them to the ruleset's day schedules. |
| 866 | `Native` | `ThermostatSetpointDualSetpoint#setHeatingSetpointTemperatureSchedule` | `resources/hvac.rb`, `resources/epmodel.rb` | Native setter infers type limits for the ruleset but not its day schedules; shim propagates them to the ruleset's day schedules. |
| 867 | **Yes** | `ThermostatSetpointDualSetpoint#setName` | `resources/hvac.rb` |  |
| 868 | **Yes** | `ThermostatSetpointDualSetpoint#setTemperatureDifferenceBetweenCutoutAndSetpoint` | `resources/hvac.rb` |  |
| 869 | **Yes** | `ThermostatSetpointDualSetpoint.new(model)` | `resources/hvac.rb` |  |
| 870 | **Yes** | `Timestep#setNumberOfTimestepsPerHour` | `resources/simcontrols.rb` |  |
| 871 |  | `UnitarySystemPerformanceMultispeed#addSupplyAirflowRatioField(field)` | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade collects per-speed ratios for serialization into extensible groups. |
| 872 |  | `UnitarySystemPerformanceMultispeed#setSingleModeOperation(value)` | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the setting for serialization into the EnergyPlus object. |
| 873 |  | `UnitarySystemPerformanceMultispeed.new(model)` | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the mode and supply-airflow ratio fields; EPModel lacks this class. |
| 874 |  | `WaterHeaterHeatPumpWrappedCondenser.new(model, coil, tank, fan, setpoint_schedule, availability_schedule)` | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim creates the wrapper and attaches the supplied components and schedules without constructing unused defaults. |
| 875 | `Native` | `WaterHeaterMixed#addToNode(node)` | `resources/waterheater.rb`, `resources/epmodel.rb` | When moving a tank from its own supply branch to another tank's outlet on the same loop, native insertion leaves the original branch behind, empty; shim removes it first. Export normalization then synchronizes the preheat tank's outlet with the branch. |
| 876 | **Yes** | `WaterHeaterMixed#ambientTemperatureSchedule` | `resources/waterheater.rb` |  |
| 877 | **Yes** | `WaterHeaterMixed#heaterFuelType` | `resources/output.rb` |  |
| 878 | **Yes** | `WaterHeaterMixed#heaterMaximumCapacity` | `resources/output.rb` |  |
| 879 | **Yes** | `WaterHeaterMixed#name` | `resources/waterheater.rb` |  |
| 880 | **Yes** | `WaterHeaterMixed#setAmbientTemperatureIndicator` | `resources/waterheater.rb` | Works for indoor tanks; for `Outdoors`, [Direct IDF Export Normalization](#direct-idf-export-normalization) adds the outdoor air node the legacy ForwardTranslator declares. |
| 881 | **Yes** | `WaterHeaterMixed#setAmbientTemperatureThermalZone` | `resources/waterheater.rb` |  |
| 882 | **Yes** | `WaterHeaterMixed#setDeadbandTemperatureDifference` | `resources/waterheater.rb` |  |
| 883 | **Yes** | `WaterHeaterMixed#setHeaterControlType` | `resources/waterheater.rb` |  |
| 884 | **Yes** | `WaterHeaterMixed#setHeaterFuelType` | `resources/waterheater.rb` |  |
| 885 | **Yes** | `WaterHeaterMixed#setHeaterMaximumCapacity` | `resources/waterheater.rb` |  |
| 886 | **Yes** | `WaterHeaterMixed#setHeaterMinimumCapacity` | `resources/waterheater.rb` |  |
| 887 | **Yes** | `WaterHeaterMixed#setHeaterThermalEfficiency` | `resources/waterheater.rb` |  |
| 888 | **Yes** | `WaterHeaterMixed#setMaximumTemperatureLimit` | `resources/waterheater.rb` |  |
| 889 | **Yes** | `WaterHeaterMixed#setName` | `resources/waterheater.rb` |  |
| 890 | **Yes** | `WaterHeaterMixed#setOffCycleLossCoefficienttoAmbientTemperature` | `resources/waterheater.rb` |  |
| 891 | **Yes** | `WaterHeaterMixed#setOffCycleLossFractiontoThermalZone` | `resources/waterheater.rb` |  |
| 892 | **Yes** | `WaterHeaterMixed#setOffCycleParasiticFuelConsumptionRate` | `resources/waterheater.rb` |  |
| 893 | **Yes** | `WaterHeaterMixed#setOffCycleParasiticFuelType` | `resources/waterheater.rb` |  |
| 894 | **Yes** | `WaterHeaterMixed#setOffCycleParasiticHeatFractiontoTank` | `resources/waterheater.rb` |  |
| 895 | **Yes** | `WaterHeaterMixed#setOnCycleLossCoefficienttoAmbientTemperature` | `resources/waterheater.rb` |  |
| 896 | **Yes** | `WaterHeaterMixed#setOnCycleLossFractiontoThermalZone` | `resources/waterheater.rb` |  |
| 897 | **Yes** | `WaterHeaterMixed#setOnCycleParasiticFuelConsumptionRate` | `resources/waterheater.rb` |  |
| 898 | **Yes** | `WaterHeaterMixed#setOnCycleParasiticFuelType` | `resources/waterheater.rb` |  |
| 899 | **Yes** | `WaterHeaterMixed#setOnCycleParasiticHeatFractiontoTank` | `resources/waterheater.rb` |  |
| 900 | **Yes** | `WaterHeaterMixed#setpointTemperatureSchedule` | `resources/waterheater.rb` |  |
| 901 | **Yes** | `WaterHeaterMixed#setSetpointTemperatureSchedule` | `resources/waterheater.rb` |  |
| 902 | **Yes** | `WaterHeaterMixed#setTankVolume` | `resources/waterheater.rb` |  |
| 903 | **Yes** | `WaterHeaterMixed.new` | `resources/waterheater.rb` |  |
| 904 | `Native` | `WaterHeaterStratified#addToNode(node)` | `resources/waterheater.rb`, `resources/epmodel.rb` | When moving a tank from its own supply branch to another tank's outlet on the same loop, native insertion leaves the original branch behind, empty; shim removes it first. Export normalization then synchronizes the preheat tank's outlet with the branch. |
| 905 | `Native` | `WaterHeaterStratified#heater1SetpointTemperatureSchedule` | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel returns an optional schedule, where OpenStudio 3.12 returns the schedule; shim unwraps it. |
| 906 | `Native` | `WaterHeaterStratified#heater2SetpointTemperatureSchedule` | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel returns an optional schedule, where OpenStudio 3.12 returns the schedule; shim unwraps it. |
| 907 | **Yes** | `WaterUseConnections#addWaterUseEquipment` | `resources/model.rb` |  |
| 908 | `Native` | `WaterUseConnections#waterUseEquipment` | `resources/waterheater.rb`, `resources/epmodel.rb` | The native vector is not iterable from Ruby. The override resolves each equipment reference at group-local field index 0, not the parent field index, so the combi source-pump EMS includes water draws. |
| 909 | **Yes** | `WaterUseConnections.new` | `resources/hotwater_appliances.rb` |  |
| 910 | **Yes** | `WaterUseEquipment#endUseSubcategory` | `resources/output.rb` |  |
| 911 | **Yes** | `WaterUseEquipment#flowRateFractionSchedule` | `resources/waterheater.rb` |  |
| 912 |  | `WaterUseEquipment#multiplier` | tests, `resources/epmodel.rb` | Used by unit tests. EnergyPlus `WaterUse:Equipment` has no multiplier field and HPXML sets none, so the shim returns OpenStudio 3.12's default of 1. |
| 913 | **Yes** | `WaterUseEquipment#setFlowRateFractionSchedule(schedule)` | `resources/model.rb` | Native; supplies legacy `Fractional` type limits to schedules without them. |
| 914 | **Yes** | `WaterUseEquipment#setName` | `resources/model.rb` |  |
| 915 |  | `WaterUseEquipment#targetTemperatureSchedule` | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim resolves the target-temperature schedule pointer. An unset pointer returns an empty optional, preserving the combi EMS fallback to the heater setpoint schedule. |
| 916 |  | `WaterUseEquipment#waterUseEquipmentDefinition` | `resources/epmodel.rb`, `resources/output.rb` | EPModel WaterUseEquipment carries the definition fields (EnergyPlus has no `WaterUse:Equipment` definition object), so the shim returns the object itself. |
| 917 |  | `WaterUseEquipment.new(definition)` | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims return the underlying EPModel object held by the definition façade. |
| 918 |  | `WaterUseEquipmentDefinition#setEndUseSubcategory` | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 919 |  | `WaterUseEquipmentDefinition#setName` | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 920 |  | `WaterUseEquipmentDefinition#setPeakFlowRate` | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 921 |  | `WaterUseEquipmentDefinition#setTargetTemperatureSchedule` | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 922 |  | `WaterUseEquipmentDefinition.new(model)` | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 923 |  | `WeatherFile.setWeatherFile(model, epw_file)` | `resources/location.rb`, `BuildResidentialHPXML/measure.rb` | Called only when `Version::UseEPModel` is false. For EPModel, `meta_measure.rb` retains the EPW path through runner reset and passes it to EnergyPlus with `-w`. |
| 924 | **Yes** | `YearDescription#assumedYear` | `resources/schedules.rb`, tests | Native; 2009 when no calendar year is set. |
| 925 | **Yes** | `YearDescription#calendarYear` | `resources/schedules.rb`, tests |  |
| 926 | **Yes** | `YearDescription#setCalendarYear` | `resources/location.rb` | Native; also sets the RunPeriod End Year (the next year if the run period wraps) and the start day of week from the begin date, so `Location.apply_year` no longer needs a `Version::UseEPModel` branch. |
| 927 | **Yes** | `ZoneCapacitanceMultiplierResearchSpecial#setHumidityCapacityMultiplier` | `resources/simcontrols.rb` |  |
| 928 | **Yes** | `ZoneCapacitanceMultiplierResearchSpecial#setTemperatureCapacityMultiplier` | `resources/simcontrols.rb` |  |
| 929 | `Native` | `ZoneHVACBaseboardConvectiveElectric#efficiency` | tests, `resources/epmodel.rb` | EPModel returns an `OptionalDouble`; shim returns a double (EnergyPlus default 1.0) as 3.12 does. |
| 930 | `Native` | `ZoneHVACBaseboardConvectiveWater#addToThermalZone` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores the baseboard's coil as a transient child (see `ZoneHVACBaseboardConvectiveWater#heatingCoil`), so under EPModel `add_baseboard_coil_to_plant_loop` calls this before adding the coil to the plant loop (see `PlantLoop#addDemandBranchForComponent`). |
| 931 | `Native` | `ZoneHVACBaseboardConvectiveWater#heatingCoil` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores the baseboard coil as a transient child, so the EPModel branch attaches the baseboard to the zone before adding its child coil to the plant loop. The legacy branch continues attaching the original coil object. |
| 932 | `Native` | `ZoneHVACDehumidifierDX#setAvailabilitySchedule(schedule)` | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel's native setter does not preserve the schedule pointer; a class-level override writes the `Availability Schedule Name` pointer directly. |
| 933 |  | `ZoneHVACFourPipeFanCoil.new(model, schedule, fan, cooling_coil, heating_coil)` | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim calls EPModel's model-only constructor, then sets the availability schedule, supply fan, cooling coil, and heating coil. EPModel creates the fan coil's `OutdoorAir:Mixer` and declares its OA node in an `OutdoorAir:NodeList`, which needs [rename tracking](#recurring-terms); otherwise [unit merging](#recurring-terms) leaves the entry stale and EnergyPlus reports a severe node connection error. OpenStudio 3.12 creates the list during forward translation, after renaming. |
| 934 | **Yes** | `ZoneMixing#name` | `resources/airflow.rb` |  |
| 935 | **Yes** | `ZoneMixing#setName` | `resources/airflow.rb` |  |
| 936 |  | `ZoneMixing#setSourceZone(zone)` | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets `Zone or Space Name`, and the setter writes `Source Zone or Space Name`. Unlike 3.12 (which assigns `alwaysOnContinuousSchedule`), the EPModel `Schedule Name` is left blank, which EnergyPlus treats as always on; the flow rate is EMS-actuated either way. |
| 937 |  | `ZoneMixing.new(zone)` | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets `Zone or Space Name`, and the setter writes `Source Zone or Space Name`. Unlike 3.12 (which assigns `alwaysOnContinuousSchedule`), the EPModel `Schedule Name` is left blank, which EnergyPlus treats as always on; the flow rate is EMS-actuated either way. |
