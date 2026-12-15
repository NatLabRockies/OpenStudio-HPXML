# EPModel Compatibility TODOs

Objective: run OpenStudio-HPXML on the OpenStudio 4.0 EPModel API with simulation results equivalent to the OpenStudio 3.12 workflow, without breaking the 3.12 workflow.

- `Version::UseEPModel` selects the temporary OpenStudio 4.0 EPModel path when `OpenStudio::EPModel` is present; when false, retain the OpenStudio 3.12 workflow.
- A shim is Ruby compatibility code in `resources/epmodel.rb` that lets existing resource code work around an EPModel API gap using available EPModel APIs. For example, `Surface#setSurfacePropertyOtherSideCoefficients` writes the coefficients pointer and boundary-condition field.
- Keep shims in `resources/epmodel.rb` and preserve existing resource calls whenever possible. When EPModel lacks a constructor, provide a compatible class-level `.new` implementation under the expected namespace; if the returned object needs downstream behavior EPModel also lacks, override that method there as well.
- `resources/epmodel.rb` is organized into sections: shared helpers and process-local state; geometry; internal loads and zones; schedules, calendar, site, and workflow; HVAC; plant loops and water heating; EMS and output objects; model-level getters, cloning, and `Model#addObjects`; and direct IDF export normalization. Add a shim to its section, and any handle-keyed state to the state block at the top. For simple field accessors, use the shared helpers instead of writing each method: `define_pointer_setters` and `define_target_getters` (object reference fields), `push_extensible_group`, and `expose_classes` (compatibility classes under `OpenStudio::Model`).
- Do not add a resource-level `Version::UseEPModel` switch merely to work around a missing API. Use resource-level switches only when EPModel requires a genuinely different algorithm or call sequence.
- Record each EPModel API gap and its current workaround in the relevant section of this TODO. After any change to the EPModel API Calls table (adding rows, or changing a **Native EPModel?** or **Works As-Is?** value), rerun the recount command under that heading and update the coverage counts. After adding or removing rows, also run the renumber command there.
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

**Coverage** of the 935 API methods in the table:

- **Native EPModel?:** 778 (83.2%)
- **Works As-Is?:** 702 (75.1%)

Recount after editing the table:

```bash
awk -F'|' '/^\| [0-9]+ \| `/ { n++; if ($4 ~ /Yes/) a++; if ($5 ~ /Yes/) w++ } END { printf "Native: %d of %d (%.1f%%); Works As-Is: %d of %d (%.1f%%)\n", a, n, 100 * a / n, w, n, 100 * w / n }' EPModel-TODO.md
```

Renumber the **#** column after adding or removing rows (rows stay in alphabetical order, so numbers after the change shift):

```bash
awk 'BEGIN { OFS = "" } /^\| [0-9]+ \| `/ { sub(/^\| [0-9]+ \|/, "| " ++n " |") } { print }' EPModel-TODO.md > EPModel-TODO.tmp && mv EPModel-TODO.tmp EPModel-TODO.md
```

OpenStudio Model API calls made by resource code (outside `resources/epmodel.rb`). Every call made during a full `workflow/sample_files/base.xml` run under EPModel is listed (traced with a Ruby `TracePoint`); calls made only by other samples are listed where they needed a shim or workaround, so working native calls specific to other samples may be missing.
**Native EPModel?** is `Yes` when EPModel provides the listed method or overload. A blank includes APIs that are missing and calls used only by the OpenStudio 3.12 branch, such as `WeatherFile.setWeatherFile`.
**Works As-Is?** is `Yes` when the observed use of the native call needs no shim or workaround. A blank means the call is not native, needs a workaround, or has not been verified without one. A native call used by another method's shim can still work as-is.
**Remaining Work / Current Handling** records the workaround in place; a workaround does not resolve the underlying SDK gap, so keep the remaining work visible alongside it.
This is an observed-call list, not a complete EPModel API inventory. Ruby core methods, comparison operators, and constructors' internal `initialize` calls are omitted; casts are listed once per target class as `ModelObject#to_<Class>`, and per-class `additionalProperties` calls fall under `ModelObject#additionalProperties`. Calls made only by the OpenStudio 3.12 branch of a resource-level `Version::UseEPModel` switch are listed too, so each switch's gap stays visible.

| # | API Method Called | Native EPModel? | Works As-Is? | File location | Remaining Work / Current Handling |
| --- | --- | --- | --- | --- | --- |
| 1 | `AdditionalProperties#getFeatureAsBoolean` |  |  | `resources/epmodel.rb`, `resources/output.rb`, `ReportSimulationOutput/measure.rb` | Process-local metadata adapter. |
| 2 | `AdditionalProperties#getFeatureAsDouble` |  |  | `resources/epmodel.rb` | Process-local metadata adapter. |
| 3 | `AdditionalProperties#getFeatureAsInteger` |  |  | `resources/epmodel.rb` | Process-local metadata adapter. |
| 4 | `AdditionalProperties#getFeatureAsString` |  |  | `resources/epmodel.rb` | Process-local metadata adapter. |
| 5 | `AdditionalProperties#setFeature` |  |  | `resources/epmodel.rb` | Process-local, handle-keyed metadata; not serialized. The `clone`, `Space#clone`, `splitSurfaceForSubSurfaces`, and `Model#addObjects` shims copy features to the new handles. |
| 6 | `AirLoopHVAC#addBranchForZone(zone, terminal)` | Yes |  | `resources/epmodel.rb` | Native EPModel branch operation delegated to by the legacy-name shim. EPModel removes any `ZoneHVACIdealLoadsAirSystem` from the zone (its port of OpenStudio 3.x clearing the legacy `ThermalZone` `useIdealAirLoads` flag), dropping the ideal air system that serves the unconditioned load fraction (e.g., `base-hvac-room-ac-only-partial-conditioning.xml` cooling unmet hours). Shim detaches those systems before the native call, then re-adds them and restores their cooling/heating priorities and sequential fraction schedules. |
| 7 | `AirLoopHVAC#demandInletNode` | Yes | Yes | `resources/airflow.rb` |  |
| 8 | `AirLoopHVAC#multiAddBranchForZone(zone, terminal)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to EPModel's `addBranchForZone(zone, terminal)`, matching the legacy overload's zone/terminal branch attachment. |
| 9 | `AirLoopHVAC#name` | Yes | Yes | `resources/airflow.rb` |  |
| 10 | `AirLoopHVAC#setAvailabilitySchedule` | Yes | Yes | `resources/hvac.rb` |  |
| 11 | `AirLoopHVAC#setDesignSupplyAirFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| 12 | `AirLoopHVAC#setName` | Yes | Yes | `resources/hvac.rb` |  |
| 13 | `AirLoopHVAC#supplyComponents` | Yes | Yes | `resources/airflow.rb` |  |
| 14 | `AirLoopHVAC#supplyFan` | Yes | Yes | `resources/airflow.rb` |  |
| 15 | `AirLoopHVAC#supplyInletNode` | Yes | Yes | `resources/hvac.rb` |  |
| 16 | `AirLoopHVAC#zoneMixer` | Yes | Yes | `resources/hvac.rb` |  |
| 17 | `AirLoopHVAC#zoneSplitter` | Yes | Yes | `resources/hvac.rb` |  |
| 18 | `AirLoopHVAC.new(model)` | Yes |  | `resources/hvac.rb`, `resources/model.rb`, `resources/epmodel.rb` | EPModel constructors create an unnamed `Schedule:Constant` as the availability schedule, orphaned once a real schedule is set (some other setters, e.g. the water heater ones, do clean up their replaced defaults). Constructor shim defaults to `alwaysOnDiscreteSchedule` as 3.12 does and removes the placeholder, so in-model `ScheduleConstant` counts match 3.12 (`tests/test_schedules.rb`). |
| 19 | `AirLoopHVACOutdoorAirSystem.new(model, controller)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native constructor takes only the model and creates a default `ControllerOutdoorAir`; shim sets the given controller and removes the orphaned default, which EnergyPlus rejects without nodes. EPModel also declares the outboard OA node in an `OutdoorAir:NodeList`, which needs [rename tracking](#recurring-terms); otherwise EnergyPlus warns that the `Controller:OutdoorAir` actuator node is not an outdoor air node (e.g., evaporative cooler `-10x` runs). |
| 20 | `AirLoopHVACUnitarySystem#addToNode` | Yes | Yes | `resources/hvac.rb` |  |
| 21 | `AirLoopHVACUnitarySystem#designSpecificationMultispeedObject` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim finds the `UnitarySystemPerformance:Multispeed` written by the setter shim and returns it as the `UnitarySystemPerformanceMultispeed` façade, whose `supplyAirflowRatioFields` report `heatingRatio`/`coolingRatio` as `OptionalDouble`s (empty for `Autosize`). |
| 22 | `AirLoopHVACUnitarySystem#setAvailabilitySchedule` | Yes | Yes | `resources/hvac.rb` |  |
| 23 | `AirLoopHVACUnitarySystem#setControllingZoneorThermostatLocation` | Yes | Yes | `resources/hvac.rb` |  |
| 24 | `AirLoopHVACUnitarySystem#setCoolingCoil` | Yes | Yes | `resources/hvac.rb` |  |
| 25 | `AirLoopHVACUnitarySystem#setDesignSpecificationMultispeedObject(performance)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level override creates an EnergyPlus `UnitarySystemPerformance:Multispeed` object with speed counts, mode, no-load ratio, and per-speed ratios, then sets the unitary's object type and name references. Missing per-speed ratios are written as `Autosize`. |
| 26 | `AirLoopHVACUnitarySystem#setFanPlacement` | Yes | Yes | `resources/hvac.rb` |  |
| 27 | `AirLoopHVACUnitarySystem#setHeatingCoil` | Yes | Yes | `resources/hvac.rb` |  |
| 28 | `AirLoopHVACUnitarySystem#setMaximumSupplyAirTemperature` | Yes | Yes | `resources/hvac.rb` |  |
| 29 | `AirLoopHVACUnitarySystem#setName` | Yes | Yes | `resources/hvac.rb` |  |
| 30 | `AirLoopHVACUnitarySystem#setSupplyAirFanOperatingModeSchedule` | Yes | Yes | `resources/hvac.rb` |  |
| 31 | `AirLoopHVACUnitarySystem#setSupplyAirFlowRateDuringCoolingOperation` | Yes | Yes | `resources/hvac.rb` |  |
| 32 | `AirLoopHVACUnitarySystem#setSupplyAirFlowRateDuringHeatingOperation` | Yes | Yes | `resources/hvac.rb` |  |
| 33 | `AirLoopHVACUnitarySystem#setSupplyAirFlowRateWhenNoCoolingorHeatingisRequired` | Yes | Yes | `resources/hvac.rb` |  |
| 34 | `AirLoopHVACUnitarySystem#setSupplyFan` | Yes | Yes | `resources/hvac.rb` |  |
| 35 | `AirLoopHVACUnitarySystem#supplyFan` | Yes | Yes | `resources/airflow.rb` |  |
| 36 | `AirLoopHVACUnitarySystem.new` | Yes | Yes | `resources/hvac.rb` |  |
| 37 | `AirLoopHVACZoneMixer#setName` | Yes | Yes | `resources/hvac.rb` |  |
| 38 | `AirLoopHVACZoneSplitter#setName` | Yes | Yes | `resources/hvac.rb` |  |
| 39 | `AirTerminalSingleDuctConstantVolumeNoReheat#setMaximumAirFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| 40 | `AirTerminalSingleDuctConstantVolumeNoReheat#setName` | Yes | Yes | `resources/hvac.rb` |  |
| 41 | `AirTerminalSingleDuctUncontrolled.new(model, schedule)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim returns the native `AirTerminalSingleDuctConstantVolumeNoReheat`, matching the legacy IDF. The previous VAV substitute caused HVAC iteration-limit warnings and increased unmet cooling in the variable-speed desuperheater sample. Explicit VAV terminals are unchanged. |
| 42 | `AvailabilityManagerDifferentialThermostat#setColdNode` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the node fields. |
| 43 | `AvailabilityManagerDifferentialThermostat#setHotNode` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the node fields. |
| 44 | `BoilerHotWater#plantLoop` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | The EPModel optional is empty for the indirect-DHW boiler. EPModel resolves its plant loop by searching plant-loop supply components; OpenStudio 3.12 retains the native relationship. |
| 45 | `CoilCoolingDXMultiSpeed#addStage(stage)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim writes the cooling stage fields to an extensible group and updates `Number of Speeds` once the second stage is added, as required by the IDD minimum. |
| 46 | `CoilCoolingDXMultiSpeed#stages` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim returns the cooling StageData façades recorded by `addStage`; this supports latent-degradation EMS and airflow checks. The list is process-local and is not reconstructed after model reload, clone, or `Model#addObjects` (EMS setup runs before `merge_unit_models`). |
| 47 | `CoilCoolingDXMultiSpeedStageData#energyInputRatioFunctionofFlowFractionCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 48 | `CoilCoolingDXMultiSpeedStageData#energyInputRatioFunctionofTemperatureCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 49 | `CoilCoolingDXMultiSpeedStageData#grossRatedCoolingCOP` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 50 | `CoilCoolingDXMultiSpeedStageData#grossRatedSensibleHeatRatio` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 51 | `CoilCoolingDXMultiSpeedStageData#grossRatedTotalCoolingCapacity` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 52 | `CoilCoolingDXMultiSpeedStageData#partLoadFractionCorrelationCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 53 | `CoilCoolingDXMultiSpeedStageData#ratedAirFlowRate` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 54 | `CoilCoolingDXMultiSpeedStageData#totalCoolingCapacityFunctionofFlowFractionCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 55 | `CoilCoolingDXMultiSpeedStageData#totalCoolingCapacityFunctionofTemperatureCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 56 | `CoilCoolingDXMultiSpeedStageData.new(model, ...)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel lacks the cooling StageData class; a compatibility class under the legacy namespace collects the existing setter calls for the `addStage` shim. |
| 57 | `CoilCoolingDXSingleSpeed#name` | Yes | Yes | `resources/hvac.rb` |  |
| 58 | `CoilCoolingDXSingleSpeed#setCondenserType` | Yes | Yes | `resources/hvac.rb` |  |
| 59 | `CoilCoolingDXSingleSpeed#setCrankcaseHeaterCapacity` | Yes | Yes | `resources/hvac.rb` |  |
| 60 | `CoilCoolingDXSingleSpeed#setLatentCapacityTimeConstant` | Yes | Yes | `resources/hvac.rb` |  |
| 61 | `CoilCoolingDXSingleSpeed#setMaximumCyclingRate` | Yes | Yes | `resources/hvac.rb` |  |
| 62 | `CoilCoolingDXSingleSpeed#setName` | Yes | Yes | `resources/hvac.rb` |  |
| 63 | `CoilCoolingDXSingleSpeed#setNominalTimeForCondensateRemovalToBegin` | Yes | Yes | `resources/hvac.rb` |  |
| 64 | `CoilCoolingDXSingleSpeed#setRatedAirFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| 65 | `CoilCoolingDXSingleSpeed#setRatedCOP` | Yes | Yes | `resources/hvac.rb` |  |
| 66 | `CoilCoolingDXSingleSpeed#setRatedSensibleHeatRatio` | Yes | Yes | `resources/hvac.rb` |  |
| 67 | `CoilCoolingDXSingleSpeed#setRatedTotalCoolingCapacity` | Yes | Yes | `resources/hvac.rb` |  |
| 68 | `CoilCoolingDXSingleSpeed#setRatioOfInitialMoistureEvaporationRateAndSteadyStateLatentCapacity` | Yes | Yes | `resources/hvac.rb` |  |
| 69 | `CoilCoolingDXSingleSpeed.new` | Yes | Yes | `resources/hvac.rb` |  |
| 70 | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` | Yes | Yes | `resources/hvac.rb` | Native; returns typed SpeedData objects with the Model accessor names used for rated flows, capacities, COPs, and airflow curves (no longer crashes, likely since the OpenStudio 8c3aedc554 SWIG submodule load-order fix). |
| 71 | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#energyInputRatioFunctionofAirFlowFractionCurve` | Yes | Yes | `resources/hvac.rb` |  |
| 72 | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedCoolingCOP` | Yes | Yes | `tests/test_hvac.rb` | Used by unit tests. |
| 73 | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedTotalCoolingCapacity` | Yes | Yes | `tests/test_hvac.rb` | Used by unit tests. |
| 74 | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitRatedAirFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| 75 | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitRatedWaterFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| 76 | `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#totalCoolingCapacityFunctionofAirFlowFractionCurve` | Yes | Yes | `resources/hvac.rb` |  |
| 77 | `CoilHeatingDXMultiSpeed#addStage(stage)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim writes the heating stage fields to an extensible group and updates `Number of Speeds` once the second stage is added, as required by the IDD minimum. |
| 78 | `CoilHeatingDXMultiSpeed#stages` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim returns the heating StageData façades recorded by `addStage`; this supports backup staging and airflow checks. The list is process-local and is not reconstructed after model reload, clone, or `Model#addObjects` (EMS setup runs before `merge_unit_models`). |
| 79 | `CoilHeatingDXMultiSpeedStageData#energyInputRatioFunctionofFlowFractionCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 80 | `CoilHeatingDXMultiSpeedStageData#energyInputRatioFunctionofTemperatureCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 81 | `CoilHeatingDXMultiSpeedStageData#grossRatedHeatingCapacity` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 82 | `CoilHeatingDXMultiSpeedStageData#grossRatedHeatingCOP` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 83 | `CoilHeatingDXMultiSpeedStageData#heatingCapacityFunctionofFlowFractionCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 84 | `CoilHeatingDXMultiSpeedStageData#heatingCapacityFunctionofTemperatureCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 85 | `CoilHeatingDXMultiSpeedStageData#partLoadFractionCorrelationCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 86 | `CoilHeatingDXMultiSpeedStageData#ratedAirFlowRate` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| 87 | `CoilHeatingDXMultiSpeedStageData.new(model, ...)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel lacks the heating StageData class; a compatibility class under the legacy namespace collects the existing setter calls for the `addStage` shim. |
| 88 | `CoilHeatingElectricMultiStage#addStage` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| 89 | `CoilHeatingElectricMultiStage#stages` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| 90 | `CoilHeatingElectricMultiStageStageData.new(model)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| 91 | `CoilHeatingGas#fuelType` | Yes | Yes | `resources/output.rb` |  |
| 92 | `CoilHeatingGas#name` | Yes | Yes | `resources/hvac.rb` |  |
| 93 | `CoilHeatingGas#setFuelType` | Yes | Yes | `resources/model.rb` |  |
| 94 | `CoilHeatingGas#setGasBurnerEfficiency` | Yes | Yes | `resources/model.rb` |  |
| 95 | `CoilHeatingGas#setName` | Yes | Yes | `resources/model.rb` |  |
| 96 | `CoilHeatingGas#setNominalCapacity` | Yes | Yes | `resources/model.rb` |  |
| 97 | `CoilHeatingGas#setOffCycleParasiticGasLoad` | Yes | Yes | `resources/model.rb` |  |
| 98 | `CoilHeatingGas#setOnCycleParasiticElectricLoad` | Yes | Yes | `resources/model.rb` |  |
| 99 | `CoilHeatingGas.new` | Yes | Yes | `resources/model.rb` |  |
| 100 | `CoilHeatingWaterBaseboard.new(model)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Native constructor leaves the required `Heating Design Capacity Per Floor Area` and `Fraction of Autosized Heating Design Capacity` fields blank, so `ZoneHVACBaseboardConvectiveWater.new` (whose `setHeatingCoil` copies them from the given coil) logs `BOOST_ASSERT`s that fail the run.log check (e.g., `base-hvac-multiple.xml`). Shim initializes them to 0.0 and 0.8, as OpenStudio 3.12's constructor does. |
| 101 | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` | Yes | Yes | `resources/hvac.rb` | Native; returns typed SpeedData objects with the Model accessor names used for rated flows, capacities, COPs, and airflow curves (no longer crashes, likely since the OpenStudio 8c3aedc554 SWIG submodule load-order fix). |
| 102 | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#energyInputRatioFunctionofAirFlowFractionCurve` | Yes | Yes | `resources/hvac.rb` |  |
| 103 | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedHeatingCapacity` | Yes | Yes | `tests/test_hvac.rb` | Used by unit tests. |
| 104 | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedHeatingCOP` | Yes | Yes | `tests/test_hvac.rb` | Used by unit tests. |
| 105 | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitRatedAirFlow` | Yes | Yes | `resources/hvac.rb` |  |
| 106 | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitRatedWaterFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| 107 | `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#totalHeatingCapacityFunctionofAirFlowFractionCurve` | Yes | Yes | `resources/hvac.rb` |  |
| 108 | `CoilWaterHeatingDesuperheater#addToHeatRejectionTarget(tank)` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim attaches the tank and connects a pair of nodes between the coil and the tank's source side. |
| 109 | `CoilWaterHeatingDesuperheater#heatRejectionTarget` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim returns the `Tank Name` target. |
| 110 | `CoilWaterHeatingDesuperheater#setHeatingSource(coil)` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Native setter writes the source pointer; shim also sets the EnergyPlus object type. |
| 111 | `Construction#name` | Yes | Yes | `resources/airflow.rb` |  |
| 112 | `Construction#reverseConstruction` | Yes | Yes | `resources/constructions.rb` |  |
| 113 | `Construction#setLayers` | Yes | Yes | `resources/model.rb` |  |
| 114 | `Construction#setName` | Yes | Yes | `resources/model.rb` |  |
| 115 | `Construction.new(model)` | Yes | Yes | `resources/model.rb` |  |
| 116 | `ConstructionBase#uFactor(film_resistance)` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | Missing EPModel method, used by `check_surface_assembly_rvalue` to verify construction R-values against HPXML assembly R-values. Shim returns 1 / (film resistance + the layers' thermal resistances) for opaque layered constructions, the glazing U-factor for a single simple glazing layer, and an empty optional otherwise, matching OpenStudio 3.12. |
| 117 | `ControllerOutdoorAir#setMinimumFractionofOutdoorAirSchedule(schedule)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native setter rejects schedules with discrete `OnOff` type limits (e.g., `alwaysOnDiscreteSchedule`, which makes evaporative cooler loops 100% outdoor air); OpenStudio 3.12 and EnergyPlus accept them. Because the rejected call logs `Cannot set the minimum fraction of outdoor air schedule because its schedule type limits are incompatible.` (failing the run.log check), the shim writes the field pointer directly for schedules with `Discrete` numeric type limits and calls the native setter otherwise. Without it, evaporative cooler results differed substantially (e.g., 4x cooling fan energy, 138 unmet hours). |
| 118 | `ConvergenceLimits#setMaximumHVACIterations` | Yes | Yes | `resources/simcontrols.rb` |  |
| 119 | `ConvergenceLimits#setMinimumSystemTimestep` | Yes | Yes | `resources/simcontrols.rb` |  |
| 120 | `CurveQuadratic#setCoefficient1Constant` | Yes | Yes | `resources/model.rb` |  |
| 121 | `CurveQuadratic#setCoefficient2x` | Yes | Yes | `resources/model.rb` |  |
| 122 | `CurveQuadratic#setCoefficient3xPOW2` | Yes | Yes | `resources/model.rb` |  |
| 123 | `CurveQuadratic#setMaximumCurveOutput` | Yes | Yes | `resources/model.rb` |  |
| 124 | `CurveQuadratic#setMaximumValueofx` | Yes | Yes | `resources/model.rb` |  |
| 125 | `CurveQuadratic#setMinimumCurveOutput` | Yes | Yes | `resources/model.rb` |  |
| 126 | `CurveQuadratic#setMinimumValueofx` | Yes | Yes | `resources/model.rb` |  |
| 127 | `CurveQuadratic#setName` | Yes | Yes | `resources/model.rb` |  |
| 128 | `CurveQuadratic.new` | Yes | Yes | `resources/model.rb` |  |
| 129 | `ElectricEquipment#definition` | Yes | Yes | tests | Used by unit tests. Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 130 | `ElectricEquipment#electricEquipmentDefinition` | Yes | Yes | tests | Used by unit tests. Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 131 | `ElectricEquipment#endUseSubcategory` | Yes | Yes | `resources/output.rb` |  |
| 132 | `ElectricEquipment#multiplier` | Yes | Yes | tests | Used by unit tests. Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 133 | `ElectricEquipment#name` | Yes | Yes | `resources/airflow.rb` |  |
| 134 | `ElectricEquipment#schedule` | Yes | Yes | tests | Used by unit tests. Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 135 | `ElectricEquipment#setEndUseSubcategory` | Yes | Yes | `resources/model.rb` |  |
| 136 | `ElectricEquipment#setName` | Yes | Yes | `resources/model.rb` |  |
| 137 | `ElectricEquipment#setSchedule(schedule)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. Shim supplies the legacy `Fractional` type limits, reused by name, when the schedule has none (the native setter adds a new, suffixed limits object for each schedule; needed for detailed `ScheduleFile` schedules created without limits), then removes the default schedules the instance constructor created once unused. |
| 138 | `ElectricEquipment#setSpace(space)` | Yes | Yes | `resources/model.rb` | Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 139 | `ElectricEquipment#space` | Yes | Yes | `resources/output.rb` | Native on `ElectricEquipmentInstance`, which `ElectricEquipment.new(definition)` returns. |
| 140 | `ElectricEquipment.new(definition)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel `ElectricEquipment` is the combined EnergyPlus object, whose constructor takes a model; shim returns `ElectricEquipmentInstance.new(definition)` (EnergyPlus `ElectricEquipment:Instance`). |
| 141 | `ElectricEquipmentDefinition#setDesignLevel` | Yes | Yes | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 142 | `ElectricEquipmentDefinition#setFractionLatent` | Yes | Yes | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 143 | `ElectricEquipmentDefinition#setFractionLost` | Yes | Yes | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 144 | `ElectricEquipmentDefinition#setFractionRadiant` | Yes | Yes | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 145 | `ElectricEquipmentDefinition#setName` | Yes | Yes | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 146 | `ElectricEquipmentDefinition.new(model)` | Yes | Yes | `resources/model.rb` | Native `ElectricEquipmentDefinition` (EnergyPlus `ElectricEquipment:Definition`). |
| 147 | `ElectricLoadCenterDistribution#addGenerator(generator)` | Yes | Yes | `resources/generator.rb`, `resources/pv.rb` | Native; like OpenStudio 3.12 it creates the `ElectricLoadCenter:Generators` list, copies the rated power onto the row, and sets `Baseload` if no operation scheme was specified. |
| 148 | `ElectricLoadCenterDistribution#electricalStorage` | Yes | Yes | `resources/output.rb` |  |
| 149 | `ElectricLoadCenterDistribution#generators` | Yes | Yes | `resources/output.rb` | Returns `Generator` objects; casts such as `to_GeneratorPVWatts` work on them. |
| 150 | `ElectricLoadCenterDistribution#inverter` | Yes | Yes | `resources/output.rb` |  |
| 151 | `ElectricLoadCenterDistribution#setElectricalStorage(storage)` | Yes | Yes | `resources/battery.rb` |  |
| 152 | `ElectricLoadCenterDistribution#setInverter(inverter)` | Yes | Yes | `resources/pv.rb` | Native; like OpenStudio 3.12 it sets `DirectCurrentWithInverter` if no bus type was specified. |
| 153 | `ElectricLoadCenterDistribution#setStorageChargePowerFractionSchedule` | Yes | Yes | `resources/battery.rb` | Native; supplies legacy `Fractional` type limits to schedules without them. |
| 154 | `ElectricLoadCenterDistribution#setStorageConverter` | Yes | Yes | `resources/battery.rb` |  |
| 155 | `ElectricLoadCenterDistribution#setStorageDischargePowerFractionSchedule` | Yes | Yes | `resources/battery.rb` | Native; supplies legacy `Fractional` type limits to schedules without them. |
| 156 | `ElectricLoadCenterDistribution#storageChargePowerFractionSchedule` | Yes | Yes | `resources/vehicle.rb` |  |
| 157 | `ElectricLoadCenterDistribution#storageConverter` | Yes | Yes | `tests/test_battery.rb`, `tests/test_vehicle.rb` | Used by unit tests. |
| 158 | `ElectricLoadCenterDistribution#storageDischargePowerFractionSchedule` | Yes | Yes | `resources/vehicle.rb` |  |
| 159 | `ElectricLoadCenterStorageLiIonNMCBattery#setThermalZone` | Yes | Yes | `resources/battery.rb`, `tests/test_battery.rb` |  |
| 160 | `ElectricLoadCenterStorageLiIonNMCBattery#thermalZone` | Yes | Yes | `resources/battery.rb`, `tests/test_battery.rb` |  |
| 161 | `EnergyManagementSystemActuator#actuatedComponent` | Yes |  | `resources/airflow.rb` | Native resolves the component by its name, so for an OtherEquipment it can return the same-named OtherEquipment:Definition (losing the shared mech vent preconditioning `HPXML_ID` and system uses, nondeterministically). The shim returns the component recorded by the constructor shim. |
| 162 | `EnergyManagementSystemActuator#name` | Yes | Yes | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/waterheater.rb` |  |
| 163 | `EnergyManagementSystemActuator#setName` | Yes | Yes | `resources/model.rb` |  |
| 164 | `EnergyManagementSystemActuator.new(model_object, component_type, control_type)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel path uses the constructor without a space argument; OpenStudio 3.12 retains its SpaceLoadInstance branch. EPModel stores the actuated component name as text, so the constructor shim adds [rename tracking](#recurring-terms). |
| 165 | `EnergyManagementSystemGlobalVariable#<=>` | Yes | Yes | `ReportSimulationOutput/measure.rb` |  |
| 166 | `EnergyManagementSystemGlobalVariable#handle` | Yes | Yes | `resources/airflow.rb` |  |
| 167 | `EnergyManagementSystemGlobalVariable#name` | Yes | Yes | `resources/airflow.rb` | Returns the Erl variable name only on the typed object (see `Model#objects`). |
| 168 | `EnergyManagementSystemGlobalVariable#setName` | Yes | Yes | `resources/model.rb` | Used by [unit merging](#recurring-terms). Writes the Erl variable name. |
| 169 | `EnergyManagementSystemGlobalVariable.new` | Yes | Yes | `resources/model.rb` |  |
| 170 | `EnergyManagementSystemOutputVariable#emsVariableObject` | Yes |  | `resources/model.rb` | Used by [unit merging](#recurring-terms), only in the OpenStudio 3.12 branch. EPModel stores the Erl name and finds the EMS object that currently has it, while OpenStudio 3.12 returns an object only for output variables made with one (whose renames propagate); HPXML makes them with a name, so under EPModel `merge_unit_models` always renames the EMS variable name. |
| 171 | `EnergyManagementSystemOutputVariable#name` | Yes | Yes | `ReportSimulationOutput/measure.rb` |  |
| 172 | `EnergyManagementSystemOutputVariable#setEMSProgramOrSubroutineName(program)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel stores the program name as text (plain alpha in the EnergyPlus IDD), so it does not follow renames as in OpenStudio 3.12. Shim records the program for [rename tracking](#recurring-terms) and calls the native setter; without it, unit-merged EMS output variables name the unprefixed program and EnergyPlus fails (e.g., `base-bldgtype-mf-whole-building.xml`). |
| 173 | `EnergyManagementSystemOutputVariable#setName` | Yes | Yes | `resources/model.rb` |  |
| 174 | `EnergyManagementSystemOutputVariable#setTypeOfDataInVariable` | Yes | Yes | `resources/model.rb` |  |
| 175 | `EnergyManagementSystemOutputVariable#setUnits` | Yes | Yes | `resources/model.rb` |  |
| 176 | `EnergyManagementSystemOutputVariable#setUpdateFrequency` | Yes | Yes | `resources/model.rb` |  |
| 177 | `EnergyManagementSystemOutputVariable.new` | Yes | Yes | `resources/model.rb` | |
| 178 | `EnergyManagementSystemProgram#addLine(line)` | Yes | Yes | `resources/hvac.rb` | Removes CR/LF and commas and keeps `!` comments as field comments. |
| 179 | `EnergyManagementSystemProgram#lines` | Yes | Yes | `resources/model.rb` | Used by [unit merging](#recurring-terms). Returns newline-terminated lines with any comment, like OpenStudio 3.x. |
| 180 | `EnergyManagementSystemProgram#name` | Yes | Yes | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/output.rb`, `resources/waterheater.rb` |  |
| 181 | `EnergyManagementSystemProgram#setLines(lines)` | Yes | Yes | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 182 | `EnergyManagementSystemProgram#setName` | Yes | Yes | `resources/model.rb` |  |
| 183 | `EnergyManagementSystemProgram.new` | Yes | Yes | `resources/model.rb` |  |
| 184 | `EnergyManagementSystemProgramCallingManager#addProgram` | Yes | Yes | `resources/model.rb` |  |
| 185 | `EnergyManagementSystemProgramCallingManager#setCallingPoint` | Yes | Yes | `resources/model.rb` |  |
| 186 | `EnergyManagementSystemProgramCallingManager#setName` | Yes | Yes | `resources/model.rb` |  |
| 187 | `EnergyManagementSystemProgramCallingManager.new` | Yes | Yes | `resources/model.rb` |  |
| 188 | `EnergyManagementSystemSensor#keyName` | Yes | Yes | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 189 | `EnergyManagementSystemSensor#name` | Yes | Yes | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/output.rb`, `resources/waterheater.rb` |  |
| 190 | `EnergyManagementSystemSensor#setKeyName` | Yes | Yes | `resources/model.rb` |  |
| 191 | `EnergyManagementSystemSensor#setName` | Yes | Yes | `resources/model.rb` |  |
| 192 | `EnergyManagementSystemSensor#setOutputVariableOrMeterName` | Yes | Yes | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 193 | `EnergyManagementSystemSensor.new(model, output_var_or_meter_name)` | Yes | Yes | `resources/model.rb` |  |
| 194 | `EnergyManagementSystemSubroutine#addLine(line)` | Yes | Yes | `resources/airflow.rb` | Same as `EnergyManagementSystemProgram#addLine`. |
| 195 | `EnergyManagementSystemSubroutine#lines` | Yes | Yes | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 196 | `EnergyManagementSystemSubroutine#name` | Yes | Yes | `resources/airflow.rb` |  |
| 197 | `EnergyManagementSystemSubroutine#setLines(lines)` | Yes | Yes | `resources/model.rb` | Used by [unit merging](#recurring-terms). |
| 198 | `EnergyManagementSystemSubroutine#setName` | Yes | Yes | `resources/model.rb` |  |
| 199 | `EnergyManagementSystemSubroutine.new` | Yes | Yes | `resources/model.rb` |  |
| 200 | `EnergyManagementSystemTrendVariable.new(model, ems_object)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel stores the EMS object's Erl name, which does not follow renames as in OpenStudio 3.12; constructor shim adds [rename tracking](#recurring-terms). |
| 201 | `EvaporativeCoolerDirectResearchSpecial.new(model, availability_schedule)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native constructor takes only the model; shim sets the availability schedule. |
| 202 | `FanSystemModel#addSpeed` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native call writes speed groups but leaves `Number of Speeds` blank. The shim writes the actual count for both EMS sensor setup and direct IDF export. |
| 203 | `FanSystemModel#designMaximumAirFlowRate` | Yes | Yes | `resources/airflow.rb` |  |
| 204 | `FanSystemModel#name` | Yes | Yes | `resources/airflow.rb`, `resources/hvac.rb` |  |
| 205 | `FanSystemModel#numberofSpeeds` | Yes |  | `resources/airflow.rb`, `resources/hvac.rb`, `resources/epmodel.rb` | Shim returns the legacy default of one when no count is set and reads the explicit count populated by the `addSpeed` shim. |
| 206 | `FanSystemModel#outletModelObject` | Yes | Yes | `resources/hvac.rb` | EPModel latent-degradation EMS sensors use the actual fan outlet node name; OpenStudio 3.12 retains its translator-generated node name. |
| 207 | `FanSystemModel#setAvailabilitySchedule` | Yes | Yes | `resources/model.rb` |  |
| 208 | `FanSystemModel#setDesignMaximumAirFlowRate` | Yes | Yes | `resources/model.rb` |  |
| 209 | `FanSystemModel#setDesignPowerSizingMethod` | Yes | Yes | `resources/model.rb` |  |
| 210 | `FanSystemModel#setElectricPowerFunctionofFlowFractionCurve` | Yes | Yes | `resources/hvac.rb` |  |
| 211 | `FanSystemModel#setElectricPowerPerUnitFlowRate` | Yes | Yes | `resources/model.rb` |  |
| 212 | `FanSystemModel#setEndUseSubcategory` | Yes | Yes | `resources/model.rb` |  |
| 213 | `FanSystemModel#setMotorEfficiency` | Yes | Yes | `resources/model.rb` |  |
| 214 | `FanSystemModel#setMotorInAirStreamFraction` | Yes | Yes | `resources/model.rb` |  |
| 215 | `FanSystemModel#setName` | Yes | Yes | `resources/model.rb` |  |
| 216 | `FanSystemModel#setSpeedControlMethod` | Yes | Yes | `resources/model.rb` |  |
| 217 | `FanSystemModel.new(model)` | Yes |  | `resources/hvac.rb`, `resources/model.rb`, `resources/epmodel.rb` | EPModel constructors create an unnamed `Schedule:Constant` as the availability schedule, orphaned once a real schedule is set (some other setters, e.g. the water heater ones, do clean up their replaced defaults). Constructor shim defaults to `alwaysOnDiscreteSchedule` as 3.12 does and removes the placeholder, so in-model `ScheduleConstant` counts match 3.12 (`tests/test_schedules.rb`). |
| 218 | `ForwardTranslator#setExcludeLCCObjects` |  |  | `resources/meta_measure.rb` | OpenStudio 3.12 only (see `ForwardTranslator#translateModel`). |
| 219 | `ForwardTranslator#translateModel(model)` |  |  | `resources/meta_measure.rb` | OpenStudio 3.12 only; the legacy ForwardTranslator accepts only OpenStudio Model. The EPModel branch exports with `Model#toIdfFile` and applies [Direct IDF Export Normalization](#direct-idf-export-normalization). |
| 220 | `FoundationKiva#addCustomBlock(material, depth, x, z)` | Yes | Yes | `resources/constructions.rb` |  |
| 221 | `FoundationKiva#customBlocks` | Yes | Yes | `resources/constructions.rb`, tests |  |
| 222 | `FoundationKiva#exteriorHorizontalInsulationMaterial` | Yes | Yes | tests |  |
| 223 | `FoundationKiva#exteriorVerticalInsulationMaterial` | Yes | Yes | tests |  |
| 224 | `FoundationKiva#interiorHorizontalInsulationMaterial` | Yes | Yes | tests |  |
| 225 | `FoundationKiva#interiorVerticalInsulationMaterial` | Yes | Yes | tests |  |
| 226 | `FoundationKiva#numberofCustomBlocks` | Yes | Yes | tests |  |
| 227 | `FoundationKiva#setExteriorHorizontalInsulationMaterial(material)` | Yes | Yes | `resources/constructions.rb` |  |
| 228 | `FoundationKiva#setExteriorVerticalInsulationMaterial(material)` | Yes | Yes | `resources/constructions.rb` |  |
| 229 | `FoundationKiva#setInitialIndoorAirTemperature` | Yes | Yes | `resources/constructions.rb` |  |
| 230 | `FoundationKiva#setInteriorHorizontalInsulationMaterial(material)` | Yes | Yes | `resources/constructions.rb` |  |
| 231 | `FoundationKiva#setInteriorVerticalInsulationMaterial(material)` | Yes | Yes | `resources/constructions.rb` |  |
| 232 | `FoundationKiva#setWallDepthBelowSlab` | Yes | Yes | `resources/constructions.rb` |  |
| 233 | `FoundationKiva#setWallHeightAboveGrade` | Yes | Yes | `resources/constructions.rb` |  |
| 234 | `FoundationKiva.new(model)` | Yes | Yes | `resources/constructions.rb` |  |
| 235 | `FoundationKivaSettings#setDeepGroundBoundaryCondition` | Yes | Yes | `resources/constructions.rb` |  |
| 236 | `FoundationKivaSettings#setDeepGroundDepth` | Yes | Yes | `resources/constructions.rb` |  |
| 237 | `FoundationKivaSettings#setFarFieldWidth` | Yes | Yes | `resources/constructions.rb` |  |
| 238 | `FoundationKivaSettings#setGroundSolarAbsorptivity` | Yes | Yes | `resources/constructions.rb` |  |
| 239 | `FoundationKivaSettings#setGroundSurfaceRoughness` | Yes | Yes | `resources/constructions.rb` |  |
| 240 | `FoundationKivaSettings#setGroundThermalAbsorptivity` | Yes | Yes | `resources/constructions.rb` |  |
| 241 | `FoundationKivaSettings#setMaximumCellGrowthCoefficient` | Yes | Yes | `resources/constructions.rb` |  |
| 242 | `FoundationKivaSettings#setMinimumCellDimension` | Yes | Yes | `resources/constructions.rb` |  |
| 243 | `FoundationKivaSettings#setSimulationTimestep` | Yes | Yes | `resources/constructions.rb` |  |
| 244 | `FoundationKivaSettings#setSoilConductivity` | Yes | Yes | `resources/constructions.rb` |  |
| 245 | `FoundationKivaSettings#setSoilDensity` | Yes | Yes | `resources/constructions.rb` |  |
| 246 | `FoundationKivaSettings#setSoilSpecificHeat` | Yes | Yes | `resources/constructions.rb` |  |
| 247 | `GeneratorMicroTurbine#electricalEfficiencyFunctionofPartLoadRatioCurve` | Yes |  | `resources/generator.rb` | Only called by the OpenStudio 3.12 branch, to remove legacy constructor default curves; the EPModel constructor creates none. |
| 248 | `GeneratorMicroTurbine#electricalEfficiencyFunctionofTemperatureCurve` | Yes |  | `resources/generator.rb` | Only called by the OpenStudio 3.12 branch, to remove legacy constructor default curves; the EPModel constructor creates none. |
| 249 | `GeneratorMicroTurbine#electricalPowerFunctionofTemperatureandElevationCurve` | Yes |  | `resources/generator.rb` | Only called by the OpenStudio 3.12 branch, to remove legacy constructor default curves; the EPModel constructor creates none. |
| 250 | `GeneratorMicroTurbine#setElectricalEfficiencyFunctionofPartLoadRatioCurve(curve)` | Yes | Yes | `resources/generator.rb` |  |
| 251 | `GeneratorMicroTurbine#setElectricalEfficiencyFunctionofTemperatureCurve(curve)` | Yes | Yes | `resources/generator.rb` |  |
| 252 | `GeneratorMicroTurbine#setElectricalPowerFunctionofTemperatureandElevationCurve(curve)` | Yes | Yes | `resources/generator.rb` |  |
| 253 | `GeneratorPVWatts.new(model, capacity)` | Yes | Yes | `resources/pv.rb` |  |
| 254 | `GroundHeatExchangerVertical#addGFunction(lnValue, gValue)` | Yes | Yes | `resources/hvac.rb` |  |
| 255 | `GroundHeatExchangerVertical#boreHoleLength` | Yes | Yes | `resources/hvac.rb` |  |
| 256 | `GroundHeatExchangerVertical#boreHoleRadius` | Yes | Yes | `resources/hvac.rb` |  |
| 257 | `GroundHeatExchangerVertical#designFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| 258 | `GroundHeatExchangerVertical#gFunctionReferenceRatio` | Yes | Yes | `resources/hvac.rb` |  |
| 259 | `GroundHeatExchangerVertical#gFunctions` | Yes | Yes | `resources/hvac.rb` |  |
| 260 | `GroundHeatExchangerVertical#groundTemperature` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to `undisturbedGroundTemperatureModel().averageSoilSurfaceTemperature`. No direct EnergyPlus field; temperature is managed by undisturbed ground model. |
| 261 | `GroundHeatExchangerVertical#groundThermalConductivity` | Yes | Yes | `resources/hvac.rb` |  |
| 262 | `GroundHeatExchangerVertical#groundThermalHeatCapacity` | Yes | Yes | `resources/hvac.rb` |  |
| 263 | `GroundHeatExchangerVertical#maximumLengthofSimulation` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim returns default OptionalInt(1). No direct EnergyPlus field; this is a known EPModel limitation. |
| 264 | `GroundHeatExchangerVertical#numberofBoreHoles` | Yes | Yes | `resources/hvac.rb` |  |
| 265 | `GroundHeatExchangerVertical#removeAllGFunctions` | Yes | Yes | `resources/hvac.rb` |  |
| 266 | `GroundHeatExchangerVertical#setBoreHoleLength(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 267 | `GroundHeatExchangerVertical#setBoreHoleRadius(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 268 | `GroundHeatExchangerVertical#setDesignFlowRate(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 269 | `GroundHeatExchangerVertical#setGFunctionReferenceRatio(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 270 | `GroundHeatExchangerVertical#setGroundTemperature(temperature)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to `undisturbedGroundTemperatureModel().setAverageSoilSurfaceTemperature()`. No direct EnergyPlus field; temperature is managed by undisturbed ground model. |
| 271 | `GroundHeatExchangerVertical#setGroundThermalConductivity(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 272 | `GroundHeatExchangerVertical#setGroundThermalHeatCapacity(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 273 | `GroundHeatExchangerVertical#setGroutThermalConductivity(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 274 | `GroundHeatExchangerVertical#setMaximumLengthofSimulation(value)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim silently succeeds (returns true). No direct EnergyPlus field; this is a known EPModel limitation. |
| 275 | `GroundHeatExchangerVertical#setNumberofBoreHoles(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 276 | `GroundHeatExchangerVertical#setPipeOutDiameter(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 277 | `GroundHeatExchangerVertical#setPipeThermalConductivity(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 278 | `GroundHeatExchangerVertical#setPipeThickness(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 279 | `GroundHeatExchangerVertical#setUTubeDistance(value)` | Yes | Yes | `resources/hvac.rb` |  |
| 280 | `GroundHeatExchangerVertical#undisturbedGroundTemperatureModel` | Yes | Yes | `resources/hvac.rb` |  |
| 281 | `GroundHeatExchangerVertical.new(model, ground_temperature_model)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Constructor shim fills the associated vertical properties object's grout and pipe thermal heat capacities using the legacy ForwardTranslator defaults of 3.90E+06 and 1.77E+06 J/m3-K. EPModel does not currently initialize these required EnergyPlus fields. |
| 282 | `HVACComponent#name` | Yes | Yes | `resources/airflow.rb` |  |
| 283 | `IdfObject#clone(keepHandle)` | Yes | Yes | `resources/epmodel.rb` | Clones a model object's backing IDF object before adding the copy to the model for the indirect-DHW loop rebuild. |
| 284 | `InsideSurfaceConvectionAlgorithm#setAlgorithm` | Yes | Yes | `resources/simcontrols.rb` |  |
| 285 | `InteriorPartitionSurface#setConstruction` | Yes | Yes | `resources/epmodel.rb` |  |
| 286 | `InteriorPartitionSurface#setName` | Yes | Yes | `resources/epmodel.rb` |  |
| 287 | `InteriorPartitionSurface#setPointer` | Yes | Yes | `resources/epmodel.rb` | Sets the Space reference. |
| 288 | `InteriorPartitionSurface#setSurfaceArea` | Yes | Yes | `resources/epmodel.rb` |  |
| 289 | `InteriorPartitionSurface.new(vertices, model)` | Yes | Yes | `resources/epmodel.rb` | Underlying object for the InternalMass compatibility façade. |
| 290 | `InternalMass#internalMassDefinition` |  |  | `resources/constructions.rb` | Returns the façade used for construction assignment. |
| 291 | `InternalMass#setName` |  |  | `resources/model.rb` | Compatibility façade. |
| 292 | `InternalMass#setSpace` |  |  | `resources/model.rb` | Compatibility façade. |
| 293 | `InternalMass.new(definition)` |  |  | `resources/model.rb` | Compatibility façade over `InteriorPartitionSurface`. |
| 294 | `InternalMassDefinition#adjacentSurface` |  |  | `resources/constructions.rb` | Returns an empty optional; EPModel internal masses have no adjacent surface. |
| 295 | `InternalMassDefinition#setConstruction` |  |  | `resources/constructions.rb` | Delegates to `InteriorPartitionSurface#setConstruction`. |
| 296 | `InternalMassDefinition#setName` |  |  | `resources/model.rb` | Delegates to `InteriorPartitionSurface#setName`. |
| 297 | `InternalMassDefinition#setSpace` |  |  | `resources/model.rb` | Writes the EnergyPlus Space reference. |
| 298 | `InternalMassDefinition#setSurfaceArea` |  |  | `resources/model.rb` | Delegates to `InteriorPartitionSurface#setSurfaceArea`. |
| 299 | `InternalMassDefinition.new(model)` |  |  | `resources/model.rb` | Creates an `InteriorPartitionSurface` with placeholder vertices, then sets its explicit area. |
| 300 | `Lights#definition` | Yes | Yes | tests | Used by unit tests. Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 301 | `Lights#endUseSubcategory` | Yes | Yes | `resources/output.rb` |  |
| 302 | `Lights#lightsDefinition` | Yes | Yes | tests | Used by unit tests. Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 303 | `Lights#multiplier` | Yes | Yes | tests | Used by unit tests. Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 304 | `Lights#schedule` | Yes | Yes | tests | Used by unit tests. Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 305 | `Lights#setEndUseSubcategory` | Yes | Yes | `resources/model.rb` |  |
| 306 | `Lights#setName` | Yes | Yes | `resources/model.rb` |  |
| 307 | `Lights#setSchedule(schedule)` | Yes |  | `resources/lighting.rb`, `resources/epmodel.rb` | Native on `LightsInstance`, which `Lights.new(definition)` returns. Shim supplies the legacy `Fractional` type limits, reused by name, when the schedule has none (the native setter adds a new, suffixed limits object for each schedule; needed for detailed `ScheduleFile` schedules created without limits), then removes the default schedules the instance constructor created once unused. |
| 308 | `Lights#setSpace` | Yes | Yes | `resources/model.rb`, `resources/internal_gains.rb` | Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 309 | `Lights#space` | Yes | Yes | `resources/output.rb` | Native on `LightsInstance`, which `Lights.new(definition)` returns. |
| 310 | `Lights.new(definition)` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | EPModel `Lights` is the combined EnergyPlus object, whose constructor takes a model; shim returns `LightsInstance.new(definition)` (EnergyPlus `Lights:Instance`). |
| 311 | `LightsDefinition#setFractionRadiant` | Yes | Yes | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 312 | `LightsDefinition#setFractionVisible` | Yes | Yes | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 313 | `LightsDefinition#setLightingLevel` | Yes | Yes | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 314 | `LightsDefinition#setName` | Yes | Yes | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 315 | `LightsDefinition#setReturnAirFraction` | Yes | Yes | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 316 | `LightsDefinition.new(model)` | Yes | Yes | `resources/model.rb` | Native `LightsDefinition` (EnergyPlus `Lights:Definition`). |
| 317 | `MasslessOpaqueMaterial#setName` | Yes | Yes | `resources/model.rb` |  |
| 318 | `MasslessOpaqueMaterial.new` | Yes | Yes | `resources/model.rb` |  |
| 319 | `Material#name` | Yes | Yes | `resources/airflow.rb` |  |
| 320 | `MeterCustom#addKeyVarGroup(key, output_variable_or_meter)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim appends a group with `Key Name` and `Output Variable or Meter Name` fields. |
| 321 | `MeterCustom#keyVarGroups` |  |  | `resources/output.rb`, `resources/model.rb`, `resources/epmodel.rb` | Used by multi-unit custom meters. Shim returns `[key, variable]` pairs from the extensible groups, matching OpenStudio 3.x. |
| 322 | `MeterCustom#removeAllKeyVarGroups` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Shim clears the extensible groups; shared with `MeterCustomDecrement`. |
| 323 | `MeterCustom#setFuelType` | Yes | Yes | `resources/model.rb` |  |
| 324 | `MeterCustom#setName` | Yes | Yes | `resources/model.rb` |  |
| 325 | `MeterCustom.new` | Yes | Yes | `resources/model.rb` |  |
| 326 | `MeterCustomDecrement#addKeyVarGroup(key, output_variable_or_meter)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shares the extensible-group shim used by `MeterCustom`. |
| 327 | `MeterCustomDecrement#keyVarGroups` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shares the `MeterCustom#keyVarGroups` shim. |
| 328 | `Model#addObject(idf_object)` | Yes | Yes | `resources/epmodel.rb` | Adds the cloned boiler and pump IDF objects used by the indirect-DHW loop rebuild. |
| 329 | `Model#addObjects(objects, check_names)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Before copying, the shim re-derives provisional `Roof`/`Ceiling` surface types from the boundary condition (as in the export normalization) and refreshes [rename-tracked](#recurring-terms) names. After copying, it carries process-local `additionalProperties` features and virtual space transformations to the new handles, and remaps space shading groups (window overhangs) to the copied spaces; otherwise the merged spaces' transformations skip their `Shading:Zone:Detailed` surfaces (unit-multiplier `-10x` overhangs shading the wrong unit). |
| 330 | `Model#alwaysOffDiscreteSchedule` | Yes | Yes | `resources/hvac.rb`, `resources/meta_measure.rb`, `resources/model.rb`, `resources/schedules.rb` | Unreferenced ones are removed by `remove_unused_schedule_constants` (see [Direct IDF Export Normalization](#direct-idf-export-normalization)). |
| 331 | `Model#alwaysOnDiscreteSchedule` | Yes | Yes | `resources/airflow.rb`, `resources/hvac.rb`, `resources/model.rb`, `resources/waterheater.rb` |  |
| 332 | `Model#getAirLoopHVACs` | Yes | Yes | `resources/airflow.rb` |  |
| 333 | `Model#getBoilerHotWaters` | Yes | Yes | `resources/waterheater.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 334 | `Model#getBuilding` | Yes | Yes | `resources/output.rb`, `ReportSimulationOutput/measure.rb`, `ReportUtilityBills/measure.rb` |  |
| 335 | `Model#getCoilCoolingDXMultiSpeeds` | Yes | Yes | `resources/waterheater.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 336 | `Model#getCoilCoolingDXSingleSpeeds` | Yes | Yes | `resources/waterheater.rb`, `tests/test_epmodel.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 337 | `Model#getCoilCoolingWaterToAirHeatPumpEquationFits` | Yes | Yes | `resources/waterheater.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 338 | `Model#getCoilCoolingWaterToAirHeatPumpVariableSpeedEquationFits` | Yes | Yes | `resources/waterheater.rb`, `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 339 | `Model#getCoilHeatingDXMultiSpeeds` | Yes | Yes | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 340 | `Model#getCoilHeatingDXSingleSpeeds` | Yes | Yes | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 341 | `Model#getCoilHeatingElectricMultiStages` | Yes | Yes | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 342 | `Model#getCoilHeatingElectrics` | Yes | Yes | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 343 | `Model#getCoilHeatingGass` | Yes | Yes | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 344 | `Model#getCoilWaterHeatingDesuperheaters` | Yes | Yes | `tests/test_water_heater.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 345 | `Model#getConstructions` | Yes | Yes | `resources/airflow.rb` |  |
| 346 | `Model#getConvergenceLimits` | Yes | Yes | `resources/simcontrols.rb` |  |
| 347 | `Model#getElectricEquipmentDefinitions` | Yes | Yes | `tests/test_airflow.rb` | Native. |
| 348 | `Model#getElectricLoadCenterDistributions` | Yes | Yes | `resources/battery.rb`, `resources/output.rb`, `resources/pv.rb`, `resources/vehicle.rb`, `ReportSimulationOutput/measure.rb`, tests | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 349 | `Model#getElectricLoadCenterStorageConverters` | Yes | Yes | `tests/test_battery.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 350 | `Model#getEnergyManagementSystemGlobalVariables` | Yes | Yes | `resources/airflow.rb`, `resources/output.rb` |  |
| 351 | `Model#getEnergyManagementSystemPrograms` | Yes | Yes | `ReportSimulationOutput/measure.rb` |  |
| 352 | `Model#getEnergyManagementSystemSensors` | Yes | Yes | `resources/airflow.rb`, `resources/hvac.rb`, `resources/output.rb` |  |
| 353 | `Model#getFoundationKivaSettings` | Yes | Yes | `resources/constructions.rb` |  |
| 354 | `Model#getGroundHeatExchangerVerticals` | Yes | Yes | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 355 | `Model#getInsideSurfaceConvectionAlgorithm` | Yes | Yes | `resources/simcontrols.rb` |  |
| 356 | `Model#getInternalMassDefinitions` |  |  | `tests/test_enclosure.rb`, `resources/epmodel.rb` | Used by unit tests. Shim returns `getInteriorPartitionSurfaces`, like `Model#getInternalMasss`. |
| 357 | `Model#getInternalMasss` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shim returns `getInteriorPartitionSurfaces`, which EPModel exports as EnergyPlus `InternalMass` objects. |
| 358 | `Model#getMaterials` | Yes | Yes | `resources/airflow.rb` |  |
| 359 | `Model#getModelObjects` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Shim delegates to `Model#objects`, which returns an Array of typed space load instances and EMS global variables (see `Model#objects`). |
| 360 | `Model#getObjectsByType` | Yes | Yes | `resources/epmodel.rb` | Enumerates generic shading IDD objects for the shading-group shim. |
| 361 | `Model#getOtherEquipmentDefinitions` | Yes | Yes | `tests/test_airflow.rb` | Native. |
| 362 | `Model#getOtherEquipments` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Counts existing equipment for unique names. Shim returns `getOtherEquipmentInstances` (likewise `getElectricEquipments`, `getLightss`, and `getPeoples`), since HPXML creates the space loads as instances. |
| 363 | `Model#getOutputControlFiles` | Yes | Yes | `resources/output.rb` |  |
| 364 | `Model#getOutputControlReportingTolerances` | Yes | Yes | `resources/output.rb` |  |
| 365 | `Model#getOutputJSON` | Yes | Yes | `resources/output.rb` |  |
| 366 | `Model#getOutputMeters` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 367 | `Model#getOutputTableMonthlys` | Yes | Yes | `resources/model.rb` |  |
| 368 | `Model#getOutputVariables` | Yes | Yes | `resources/model.rb` |  |
| 369 | `Model#getOutsideSurfaceConvectionAlgorithm` | Yes | Yes | `resources/simcontrols.rb` |  |
| 370 | `Model#getPumpVariableSpeeds` | Yes | Yes | `tests/test_hvac.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 371 | `Model#getRunPeriod` | Yes | Yes | `resources/simcontrols.rb` |  |
| 372 | `Model#getRunPeriodControlDaylightSavingTime` | Yes | Yes | `resources/location.rb` |  |
| 373 | `Model#getScheduleFixedIntervals` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel has no interval schedules (HPXML detailed schedules use ScheduleFile), so the shim returns an empty list. |
| 374 | `Model#getScheduleTypeLimitss` | Yes | Yes | `resources/model.rb` |  |
| 375 | `Model#getShadingSurfaceGroups` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the process-local groups (see `ShadingSurfaceGroup.new`) that own `Shading:Building:Detailed` or `Shading:Zone:Detailed` objects. |
| 376 | `Model#getShadowCalculation` | Yes | Yes | `resources/simcontrols.rb` |  |
| 377 | `Model#getSimpleGlazings` | Yes | Yes | `resources/model.rb` |  |
| 378 | `Model#getSimulationControl` | Yes | Yes | `resources/simcontrols.rb` |  |
| 379 | `Model#getSite` | Yes | Yes | `resources/location.rb` |  |
| 380 | `Model#getSiteGroundTemperatureShallow` | Yes | Yes | `resources/location.rb` |  |
| 381 | `Model#getSiteWaterMainsTemperature` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| 382 | `Model#getSolarCollectorFlatPlateWaters` | Yes | Yes | `tests/test_water_heater.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 383 | `Model#getSolarCollectorIntegralCollectorStorages` | Yes | Yes | `tests/test_water_heater.rb` | Native collection getter no longer segfaults (fixed by OpenStudio 8c3aedc554, SWIG submodule load order). |
| 384 | `Model#getSpaces` | Yes | Yes | `resources/waterheater.rb` |  |
| 385 | `Model#getStandardOpaqueMaterials` | Yes | Yes | `resources/model.rb` |  |
| 386 | `Model#getSurfacePropertyExposedFoundationPerimeters` | Yes | Yes | tests |  |
| 387 | `Model#getSurfaces` | Yes | Yes | `resources/geometry.rb` |  |
| 388 | `Model#getThermalZones` | Yes | Yes | `resources/output.rb`, `ReportSimulationOutput/measure.rb` |  |
| 389 | `Model#getTimestep` | Yes | Yes | `resources/simcontrols.rb` |  |
| 390 | `Model#getWeatherFile` |  |  | `resources/meta_measure.rb` | Missing EPModel method; called only by the OpenStudio 3.12 branch to find the EPW path. The EPModel branch uses `runner.lastEpwFilePath` (see `OSRunner#setLastEpwFilePath`). |
| 391 | `Model#getYearDescription` | Yes | Yes | `resources/location.rb`, `resources/schedules.rb`, tests | Native; creates the RunPeriod if missing and stores the calendar year in its year fields. |
| 392 | `Model#getZoneCapacitanceMultiplierResearchSpecial` | Yes | Yes | `resources/simcontrols.rb` |  |
| 393 | `Model#getZoneHVACDehumidifierDXs` | Yes | Yes | `resources/output.rb` |  |
| 394 | `Model#getZoneHVACFourPipeFanCoils` | Yes | Yes | `resources/airflow.rb` |  |
| 395 | `Model#objects` | Yes |  | `resources/model.rb`, `resources/meta_measure.rb`, `resources/epmodel.rb` | Native method returns untyped `WorkspaceObject`s, whose `name` is empty for `EnergyManagementSystemGlobalVariable` (EPModel returns the Erl variable name only on the typed object), and which lack the space load instance casts (`to_ElectricEquipmentInstance`, ...; `IdfObject` defines only the casts to the combined objects). Shim substitutes the typed objects so `prefix_object_names` renames them and output lookups (`Outputs.get_object_outputs_by_key`) find the space loads. |
| 396 | `Model#setStrictnessLevel` | Yes | Yes | `measure.rb` |  |
| 397 | `Model#to_s` | Yes |  | `resources/output.rb` | Called only by the OpenStudio 3.12 branch to write the debug `in.osm`; under EPModel it returns EnergyPlus IDF text, so the file is not written (see [Debug Output](#debug-output)). |
| 398 | `Model#toIdfFile` | Yes |  | `resources/epmodel.rb`, `resources/meta_measure.rb` | Used for direct EPModel export because the legacy ForwardTranslator accepts only OpenStudio Model. See [Direct IDF Export Normalization](#direct-idf-export-normalization). Shim first applies the virtual space transformations to the vertices, as the legacy ForwardTranslator does. |
| 399 | `Model#workflowJSON` | Yes | Yes | `resources/model.rb` | `add_schedule_file` registers schedule-file directories with `filePaths`/`addFilePath`; the `ScheduleFile.new` shim resolves file names against them. |
| 400 | `Model#yearDescription` | Yes | Yes | `resources/location.rb`, `resources/schedules.rb`, tests | Native; empty until a RunPeriod exists, as 3.12 is until a YearDescription exists. |
| 401 | `Model.intersectSurfaces(spaces)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Shim converts each space's vertices to building coordinates, calls the native function, then converts them back. |
| 402 | `Model.matchSurfaces(spaces)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Shim converts each space's vertices to building coordinates, calls the native function, then converts them back. |
| 403 | `Model.new` | Yes | Yes | `resources/meta_measure.rb` |  |
| 404 | `ModelObject class .iddObjectType` | Yes | Yes | `resources/model.rb` | `merge_unit_models` finds unique objects by `OpenStudio::Model.const_get(osm_class).iddObjectType`, which returns `OS:` types in OpenStudio 3.x and EnergyPlus types in EPModel. |
| 405 | `ModelObject#additionalProperties` |  |  | `resources/epmodel.rb` | Returns the process-local compatibility adapter. |
| 406 | `ModelObject#clone(model)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Most EPModel classes inherit `IdfObject#clone`, which does not add the copy to the model (so casts like `clone.to_ScheduleConstant` fail). Shim adds the copy to the model and returns the typed object via `Model#get<Class>(handle)`, with its features. Classes with their own `clone` (e.g., `Loop`, the `Space` shim) are unaffected; `IdfObject#clone(keep_handle)` still uses the native method. |
| 407 | `ModelObject#clone` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Most EPModel classes inherit `IdfObject#clone`, which does not add the copy to the model (so casts like `clone.to_ScheduleConstant` fail). Shim adds the copy to the model and returns the typed object via `Model#get<Class>(handle)`, with its features. Classes with their own `clone` (e.g., `Loop`, the `Space` shim) are unaffected; `IdfObject#clone(keep_handle)` still uses the native method. |
| 408 | `ModelObject#directUseCount` |  |  | `resources/meta_measure.rb` | Missing EPModel method; called only by the OpenStudio 3.12 branch to remove unused always-on/off schedules from the translated workspace. The EPModel branch calls `remove_unused_schedule_constants` instead. |
| 409 | `ModelObject#getTarget` | Yes | Yes | `resources/epmodel.rb` | Resolves object references in association shims. |
| 410 | `ModelObject#iddObject` | Yes | Yes | `resources/epmodel.rb`, `resources/location.rb`, `resources/schedules.rb` | Used for generic RunPeriod field access and shim field lookup. |
| 411 | `ModelObject#name` | Yes | Yes | `resources/airflow.rb` |  |
| 412 | `ModelObject#setPointer` | Yes | Yes | `resources/epmodel.rb` | Used by relationship shims. |
| 413 | `ModelObject#to_AdditionalProperties` |  |  | `resources/output.rb`, `resources/meta_measure.rb`, `ReportSimulationOutput/measure.rb` | Cast is used only on the OpenStudio 3.12 path; EPModel uses a process-local `additionalProperties` adapter instead of model objects. |
| 414 | `ModelObject#to_AirLoopHVACUnitarySystem` | Yes | Yes | `resources/airflow.rb` |  |
| 415 | `ModelObject#to_BoilerHotWater` | Yes | Yes | `resources/output.rb` |  |
| 416 | `ModelObject#to_CoilCoolingDXMultiSpeed` | Yes | Yes | `resources/output.rb` |  |
| 417 | `ModelObject#to_CoilCoolingDXSingleSpeed` | Yes | Yes | `resources/output.rb` |  |
| 418 | `ModelObject#to_CoilCoolingWaterToAirHeatPumpEquationFit` | Yes | Yes | `resources/output.rb` |  |
| 419 | `ModelObject#to_CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit` | Yes | Yes | `resources/output.rb` |  |
| 420 | `ModelObject#to_CoilHeatingDXMultiSpeed` | Yes | Yes | `resources/output.rb` |  |
| 421 | `ModelObject#to_CoilHeatingDXSingleSpeed` | Yes | Yes | `resources/output.rb` |  |
| 422 | `ModelObject#to_CoilHeatingElectric` | Yes | Yes | `resources/output.rb` |  |
| 423 | `ModelObject#to_CoilHeatingElectricMultiStage` | Yes | Yes | `resources/output.rb` |  |
| 424 | `ModelObject#to_CoilHeatingGas` | Yes | Yes | `resources/output.rb` |  |
| 425 | `ModelObject#to_CoilHeatingWaterToAirHeatPumpEquationFit` | Yes | Yes | `resources/output.rb` |  |
| 426 | `ModelObject#to_CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit` | Yes | Yes | `resources/output.rb` |  |
| 427 | `ModelObject#to_CoilWaterHeatingAirToWaterHeatPumpWrapped` | Yes | Yes | `resources/output.rb` |  |
| 428 | `ModelObject#to_CoilWaterHeatingDesuperheater` | Yes | Yes | `resources/output.rb` |  |
| 429 | `ModelObject#to_ElectricEquipment` | Yes |  | `resources/output.rb`, `resources/epmodel.rb` | Shim returns `to_ElectricEquipmentInstance` (the native cast is to the combined EnergyPlus `ElectricEquipment` object). |
| 430 | `ModelObject#to_ElectricLoadCenterInverterPVWatts` | Yes | Yes | `resources/output.rb` |  |
| 431 | `ModelObject#to_ElectricLoadCenterStorageLiIonNMCBattery` | Yes | Yes | `resources/output.rb` |  |
| 432 | `ModelObject#to_EnergyManagementSystemOutputVariable` | Yes | Yes | `resources/output.rb` |  |
| 433 | `ModelObject#to_EvaporativeCoolerDirectResearchSpecial` | Yes | Yes | `resources/output.rb` |  |
| 434 | `ModelObject#to_FanSystemModel` | Yes | Yes | `resources/output.rb` |  |
| 435 | `ModelObject#to_GeneratorMicroTurbine` | Yes | Yes | `resources/output.rb` |  |
| 436 | `ModelObject#to_GeneratorPVWatts` | Yes | Yes | `resources/output.rb` |  |
| 437 | `ModelObject#to_Lights` | Yes |  | `resources/output.rb`, `resources/epmodel.rb` | Shim returns `to_LightsInstance` (the native cast is to the combined EnergyPlus `Lights` object). |
| 438 | `ModelObject#to_Node` | Yes | Yes | `resources/airflow.rb` |  |
| 439 | `ModelObject#to_OtherEquipment` | Yes |  | `resources/output.rb`, `resources/epmodel.rb` | Shim returns `to_OtherEquipmentInstance` (the native cast is to the combined EnergyPlus `OtherEquipment` object). |
| 440 | `ModelObject#to_PumpConstantSpeed` | Yes | Yes | `resources/output.rb` |  |
| 441 | `ModelObject#to_ScheduleConstant` | Yes | Yes | `resources/schedules.rb` |  |
| 442 | `ModelObject#to_SpaceLoadInstance` | Yes |  | `resources/model.rb` | Used only by the OpenStudio 3.12 actuator path; the EPModel path uses the actuator constructor without the space. |
| 443 | `ModelObject#to_WaterHeaterMixed` | Yes | Yes | `resources/output.rb` |  |
| 444 | `ModelObject#to_WaterHeaterStratified` | Yes | Yes | `resources/output.rb` |  |
| 445 | `ModelObject#to_WaterUseConnections` | Yes | Yes | `resources/output.rb` |  |
| 446 | `ModelObject#to_WaterUseEquipment` | Yes | Yes | `resources/output.rb` |  |
| 447 | `ModelObject#to_ZoneHVACBaseboardConvectiveElectric` | Yes | Yes | `resources/output.rb` |  |
| 448 | `ModelObject#to_ZoneHVACBaseboardConvectiveWater` | Yes | Yes | `resources/output.rb` |  |
| 449 | `ModelObject#to_ZoneHVACDehumidifierDX` | Yes | Yes | `resources/output.rb` |  |
| 450 | `Node#airLoopHVAC` | Yes | Yes | `resources/airflow.rb` |  |
| 451 | `Node#name` | Yes | Yes | `resources/airflow.rb` |  |
| 452 | `Node#setpointManagers` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel returns a vector that is not iterable from Ruby; the EPModel resource branch finds scheduled setpoint managers by their target node. The helper is intentionally narrower than the general getter, so a class-level override would change its semantics. |
| 453 | `OptionalAirLoopHVAC#get` | Yes | Yes | `resources/airflow.rb` |  |
| 454 | `OptionalAirLoopHVACUnitarySystem#get` | Yes | Yes | `resources/airflow.rb` |  |
| 455 | `OptionalAirLoopHVACUnitarySystem#is_initialized` | Yes | Yes | `resources/airflow.rb` |  |
| 456 | `OptionalBoilerHotWater#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 457 | `OptionalCoilCoolingDXMultiSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 458 | `OptionalCoilCoolingDXSingleSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 459 | `OptionalCoilCoolingWaterToAirHeatPumpEquationFit#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 460 | `OptionalCoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 461 | `OptionalCoilHeatingDXMultiSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 462 | `OptionalCoilHeatingDXSingleSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 463 | `OptionalCoilHeatingElectric#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 464 | `OptionalCoilHeatingElectricMultiStage#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 465 | `OptionalCoilHeatingGas#get` | Yes | Yes | `resources/output.rb` |  |
| 466 | `OptionalCoilHeatingGas#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 467 | `OptionalCoilHeatingWaterToAirHeatPumpEquationFit#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 468 | `OptionalCoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 469 | `OptionalCoilWaterHeatingAirToWaterHeatPumpWrapped#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 470 | `OptionalCoilWaterHeatingDesuperheater#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 471 | `OptionalElectricEquipment#get` | Yes | Yes | `resources/output.rb` |  |
| 472 | `OptionalElectricEquipment#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 473 | `OptionalElectricLoadCenterInverterPVWatts#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 474 | `OptionalElectricLoadCenterStorageLiIonNMCBattery#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 475 | `OptionalEnergyManagementSystemOutputVariable#get` | Yes | Yes | `resources/output.rb` |  |
| 476 | `OptionalEnergyManagementSystemOutputVariable#is_initialized` | Yes | Yes | `resources/output.rb`, `resources/waterheater.rb`, `ReportSimulationOutput/measure.rb` |  |
| 477 | `OptionalEvaporativeCoolerDirectResearchSpecial#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 478 | `OptionalFanSystemModel#get` | Yes | Yes | `resources/airflow.rb` |  |
| 479 | `OptionalFanSystemModel#is_initialized` | Yes | Yes | `resources/airflow.rb`, `resources/output.rb` |  |
| 480 | `OptionalFoundationKiva#get` | Yes | Yes | `resources/geometry.rb` |  |
| 481 | `OptionalGeneratorMicroTurbine#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 482 | `OptionalGeneratorPVWatts#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 483 | `OptionalHVACComponent#get` | Yes | Yes | `resources/airflow.rb` |  |
| 484 | `OptionalHVACComponent#is_initialized` | Yes | Yes | `resources/airflow.rb` |  |
| 485 | `OptionalLights#get` | Yes | Yes | `resources/output.rb` |  |
| 486 | `OptionalLights#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 487 | `OptionalModel#get` | Yes | Yes | `ReportSimulationOutput/measure.rb`, `ReportUtilityBills/measure.rb` |  |
| 488 | `OptionalNode#get` | Yes | Yes | `resources/airflow.rb` |  |
| 489 | `OptionalOtherEquipment#get` | Yes | Yes | `resources/output.rb` |  |
| 490 | `OptionalOtherEquipment#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 491 | `OptionalPumpConstantSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 492 | `OptionalSchedule#get` | Yes | Yes | `resources/constructions.rb` |  |
| 493 | `OptionalSchedule#is_initialized` | Yes | Yes | `resources/waterheater.rb` |  |
| 494 | `OptionalScheduleConstant#is_initialized` | Yes | Yes | `resources/schedules.rb` |  |
| 495 | `OptionalScheduleRuleset#get` | Yes | Yes | `resources/constructions.rb` |  |
| 496 | `OptionalScheduleRuleset#is_initialized` | Yes | Yes | `resources/constructions.rb` |  |
| 497 | `OptionalSpace#get` | Yes | Yes | `resources/airflow.rb`, `resources/output.rb` |  |
| 498 | `OptionalSpace#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 499 | `OptionalSurface#get` | Yes | Yes | `resources/geometry.rb` |  |
| 500 | `OptionalSurface#is_initialized` | Yes | Yes | `resources/constructions.rb` |  |
| 501 | `OptionalSurface.new` | Yes | Yes | `resources/epmodel.rb` | Empty optional returned by the InternalMass compatibility façade. |
| 502 | `OptionalThermalZone#get` | Yes | Yes | `resources/geometry.rb`, `resources/hvac.rb` |  |
| 503 | `OptionalThermostatSetpointDualSetpoint#get` | Yes | Yes | `resources/constructions.rb` |  |
| 504 | `OptionalThermostatSetpointDualSetpoint#is_initialized` | Yes | Yes | `resources/constructions.rb` |  |
| 505 | `OptionalWaterHeaterMixed#get` | Yes | Yes | `resources/output.rb` |  |
| 506 | `OptionalWaterHeaterMixed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 507 | `OptionalWaterHeaterStratified#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 508 | `OptionalWaterUseConnections#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 509 | `OptionalWaterUseEquipment#get` | Yes | Yes | `resources/output.rb` |  |
| 510 | `OptionalWaterUseEquipment#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 511 | `OptionalZoneHVACBaseboardConvectiveElectric#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 512 | `OptionalZoneHVACBaseboardConvectiveWater#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 513 | `OptionalZoneHVACDehumidifierDX#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| 514 | `OSRunner#setLastEpwFilePath(path)` | Yes |  | `measure.rb`, `resources/epmodel.rb` | The OpenStudio 4.0 workflow resolves the weather file only at initialization (OSW `weather_file` or seed model) and runs EnergyPlus on `<run dir>/in.epw`; unlike 3.x, it ignores a weather file set by a model measure, so OSW runs failed with "no weather file found". When running under an OSW, the shim also copies the EPW to the workflow run directory as `in.epw`. Remaining work: the 4.0 workflow should pick up `runner.lastEpwFilePath` after model measures. |
| 515 | `OtherEquipment#definition` | Yes | Yes | tests | Used by unit tests. Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 516 | `OtherEquipment#endUseSubcategory` | Yes | Yes | `resources/output.rb`, `resources/waterheater.rb` |  |
| 517 | `OtherEquipment#fuelType` | Yes | Yes | `resources/output.rb` |  |
| 518 | `OtherEquipment#multiplier` | Yes | Yes | tests | Used by unit tests. Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 519 | `OtherEquipment#name` | Yes | Yes | `resources/airflow.rb`, `resources/hvac.rb` |  |
| 520 | `OtherEquipment#otherEquipmentDefinition` | Yes | Yes | tests | Used by unit tests. Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 521 | `OtherEquipment#schedule` | Yes | Yes | tests | Used by unit tests. Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 522 | `OtherEquipment#setEndUseSubcategory` | Yes | Yes | `resources/model.rb` |  |
| 523 | `OtherEquipment#setFuelType` | Yes | Yes | `resources/model.rb` |  |
| 524 | `OtherEquipment#setName` | Yes | Yes | `resources/model.rb` |  |
| 525 | `OtherEquipment#setSchedule(schedule)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. Shim removes the default schedules the instance constructor created once unused. |
| 526 | `OtherEquipment#setSpace(space)` | Yes | Yes | `resources/model.rb` | Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 527 | `OtherEquipment#space` | Yes | Yes | `resources/output.rb` | Native on `OtherEquipmentInstance`, which `OtherEquipment.new(definition)` returns. |
| 528 | `OtherEquipment.new(definition)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel `OtherEquipment` is the combined EnergyPlus object, whose constructor takes a model; shim returns `OtherEquipmentInstance.new(definition)` (EnergyPlus `OtherEquipment:Instance`). |
| 529 | `OtherEquipmentDefinition#setDesignLevel` | Yes | Yes | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 530 | `OtherEquipmentDefinition#setFractionLatent` | Yes | Yes | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 531 | `OtherEquipmentDefinition#setFractionLost` | Yes | Yes | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 532 | `OtherEquipmentDefinition#setFractionRadiant` | Yes | Yes | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 533 | `OtherEquipmentDefinition#setName` | Yes | Yes | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 534 | `OtherEquipmentDefinition.new(model)` | Yes | Yes | `resources/model.rb` | Native `OtherEquipmentDefinition` (EnergyPlus `OtherEquipment:Definition`). |
| 535 | `OutputControlFiles#setOutputAUDIT` | Yes | Yes | `resources/output.rb` |  |
| 536 | `OutputControlFiles#setOutputBND` | Yes | Yes | `resources/output.rb` |  |
| 537 | `OutputControlFiles#setOutputCSV` | Yes | Yes | `resources/output.rb` |  |
| 538 | `OutputControlFiles#setOutputEIO` | Yes | Yes | `resources/output.rb` |  |
| 539 | `OutputControlFiles#setOutputESO` | Yes | Yes | `resources/output.rb` |  |
| 540 | `OutputControlFiles#setOutputMDD` | Yes | Yes | `resources/output.rb` |  |
| 541 | `OutputControlFiles#setOutputMTD` | Yes | Yes | `resources/output.rb` |  |
| 542 | `OutputControlFiles#setOutputMTR` | Yes | Yes | `resources/output.rb` |  |
| 543 | `OutputControlFiles#setOutputPerfLog` | Yes | Yes | `resources/output.rb` |  |
| 544 | `OutputControlFiles#setOutputRDD` | Yes | Yes | `resources/output.rb` |  |
| 545 | `OutputControlFiles#setOutputSHD` | Yes | Yes | `resources/output.rb` |  |
| 546 | `OutputControlFiles#setOutputSQLite` | Yes |  | `resources/output.rb` | Native setter, but EnergyPlus writes an empty `eplusout.sql` unless [Direct IDF Export Normalization](#direct-idf-export-normalization) adds the `Output:SQLite` object the legacy ForwardTranslator adds. |
| 547 | `OutputControlFiles#setOutputTabular` | Yes |  | `resources/output.rb` | Native setter; [Direct IDF Export Normalization](#direct-idf-export-normalization) adds the legacy ForwardTranslator's `AllSummary` reports and HTML table style when missing. |
| 548 | `OutputControlReportingTolerances#setToleranceforTimeCoolingSetpointNotMet` | Yes | Yes | `resources/output.rb` |  |
| 549 | `OutputControlReportingTolerances#setToleranceforTimeHeatingSetpointNotMet` | Yes | Yes | `resources/output.rb` |  |
| 550 | `OutputDiagnostics#addKey(key)` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. EPModel exposes no OutputDiagnostics methods; shim appends a `Key` extensible group, skipping duplicates like OpenStudio 3.x. |
| 551 | `OutputJSON#setOptionType` | Yes | Yes | `resources/output.rb` |  |
| 552 | `OutputJSON#setOutputJSON` | Yes | Yes | `resources/output.rb` |  |
| 553 | `OutputJSON#setOutputMessagePack` | Yes | Yes | `resources/output.rb` |  |
| 554 | `OutputMeter#name` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 555 | `OutputMeter#reportingFrequency` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 556 | `OutputMeter#setName` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 557 | `OutputMeter#setReportingFrequency` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 558 | `OutputMeter.new(model)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| 559 | `OutputTableMonthly#addMonthlyVariableGroup` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| 560 | `OutputTableMonthly#digitsAfterDecimal` | Yes | Yes | `resources/model.rb` |  |
| 561 | `OutputTableMonthly#getMonthlyVariableGroup` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| 562 | `OutputTableMonthly#name` | Yes | Yes | `resources/model.rb` |  |
| 563 | `OutputTableMonthly#numberofMonthlyVariableGroups` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| 564 | `OutputTableMonthly#setDigitsAfterDecimal` | Yes | Yes | `resources/model.rb` |  |
| 565 | `OutputTableMonthly#setName` | Yes | Yes | `resources/model.rb` |  |
| 566 | `OutputTableMonthly.new` | Yes | Yes | `resources/model.rb` |  |
| 567 | `OutputVariable#keyValue` | Yes | Yes | `resources/model.rb` |  |
| 568 | `OutputVariable#setKeyValue` | Yes | Yes | `resources/model.rb` |  |
| 569 | `OutputVariable#setReportingFrequency` | Yes | Yes | `resources/model.rb` |  |
| 570 | `OutputVariable#variableName` | Yes | Yes | `resources/model.rb` |  |
| 571 | `OutputVariable.new` | Yes | Yes | `resources/model.rb` |  |
| 572 | `OutsideSurfaceConvectionAlgorithm#setAlgorithm` | Yes | Yes | `resources/simcontrols.rb` |  |
| 573 | `People#activityLevelSchedule` | Yes | Yes | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 574 | `People#definition` | Yes | Yes | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 575 | `People#multiplier` | Yes | Yes | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 576 | `People#numberOfPeople` | Yes | Yes | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 577 | `People#numberofPeopleSchedule` | Yes | Yes | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 578 | `People#peopleDefinition` | Yes | Yes | tests | Used by unit tests. Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 579 | `People#setActivityLevelSchedule(schedule)` | Yes |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Native on `PeopleInstance`, which `People.new(definition)` returns. Shim supplies the legacy `ActivityLevel` type limits, reused by name, when the schedule has none (the native setter adds a new, suffixed limits object for each schedule; needed for detailed `ScheduleFile` schedules created without limits), then removes the default schedules the instance constructor created once unused. |
| 580 | `People#setName` | Yes | Yes | `resources/internal_gains.rb` |  |
| 581 | `People#setNumberofPeopleSchedule(schedule)` | Yes |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Native on `PeopleInstance`, which `People.new(definition)` returns. Shim supplies the legacy `Fractional` type limits, reused by name, when the schedule has none (the native setter adds a new, suffixed limits object for each schedule; needed for detailed `ScheduleFile` schedules created without limits), then removes the default schedules the instance constructor created once unused. |
| 582 | `People#setSpace` | Yes | Yes | `resources/model.rb`, `resources/internal_gains.rb` | Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 583 | `People#space` | Yes | Yes | `resources/output.rb` | Native on `PeopleInstance`, which `People.new(definition)` returns. |
| 584 | `People.new(definition)` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | EPModel `People` is the combined EnergyPlus object, whose constructor takes a model; shim returns `PeopleInstance.new(definition)` (EnergyPlus `People:Instance`). |
| 585 | `PeopleDefinition#sensibleHeatFraction` | Yes | Yes | tests | Used by unit tests. Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 586 | `PeopleDefinition#setCarbonDioxideGenerationRate` | Yes | Yes | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 587 | `PeopleDefinition#setEnableASHRAE55ComfortWarnings` | Yes | Yes | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 588 | `PeopleDefinition#setFractionRadiant` | Yes | Yes | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 589 | `PeopleDefinition#setMeanRadiantTemperatureCalculationType(value)` | Yes |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Shim maps the legacy OpenStudio `ZoneAveraged` value to `EnclosureAveraged`; the native setter writes `ZoneAveraged`, which EnergyPlus 26.2 rejects. |
| 590 | `PeopleDefinition#setName` | Yes | Yes | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 591 | `PeopleDefinition#setNumberofPeople` | Yes | Yes | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 592 | `PeopleDefinition#setSensibleHeatFraction` | Yes | Yes | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 593 | `PeopleDefinition.new(model)` | Yes | Yes | `resources/internal_gains.rb` | Native `PeopleDefinition` (EnergyPlus `People:Definition`). |
| 594 | `PipeAdiabatic#addToNode` | Yes | Yes | `resources/waterheater.rb` |  |
| 595 | `PipeAdiabatic.new` | Yes | Yes | `resources/model.rb` |  |
| 596 | `PlantLoop#addAvailabilityManager(availability_manager)` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel SDK gap: only `AvailabilityManagerNightCycle` derives from `AvailabilityManager`, so the native method rejects other types (e.g., `AvailabilityManagerDifferentialThermostat`). Shim appends them to the loop's `AvailabilityManagerAssignmentList` by object type and name. |
| 597 | `PlantLoop#addDemandBranchForComponent` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | For water baseboards, the OpenStudio 3.12 branch adds the coil to the loop before creating the baseboard; the EPModel branch (`add_baseboard_coil_to_plant_loop`) adds the baseboard's transient child coil after attaching the baseboard to the zone (see `ZoneHVACBaseboardConvectiveWater#heatingCoil`). |
| 598 | `PlantLoop#addSupplyBranchForComponent` | Yes | Yes | `resources/waterheater.rb` |  |
| 599 | `PlantLoop#clone(model)` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel's `Loop::clone` currently returns an empty Catchall object. The indirect-DHW path rebuilds a dedicated boiler loop in the EPModel compatibility layer by copying loop/sizing settings and recreating boiler-side components; general loop cloning remains an SDK gap. |
| 600 | `PlantLoop#fluidType` | Yes |  | tests, `resources/epmodel.rb` | After the `setGlycolFluidType` shim the native getter returns `UserDefinedFluidType`; shim reports the referenced `FluidProperties:GlycolConcentration` glycol type (e.g., `PropyleneGlycol`) as 3.12 does. |
| 601 | `PlantLoop#setFluidType` | Yes | Yes | `resources/model.rb` | Used for non-glycol loops by both builds; glycol loops use `PlantLoop#setGlycolFluidType` under EPModel. |
| 602 | `PlantLoop#setGlycolConcentration` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel's native implementation does not successfully preserve the legacy concentration on the EnergyPlus PlantLoop. The EPModel path instead uses `setGlycolFluidType` to create glycol property objects and set `UserDefinedFluidType`, preserving the requested concentration. |
| 603 | `PlantLoop#setGlycolFluidType(glycol_type, concentration)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Compatibility helper creates `FluidProperties:GlycolConcentration` and `FluidProperties:Name` and links the PlantLoop to them. The 3.12 path retains its native fluid type and concentration setters. |
| 604 | `PlantLoop#setLoadDistributionScheme(scheme)` | Yes | Yes | `resources/epmodel.rb` | Copies the source loop's setting when rebuilding the dedicated indirect-DHW loop. See [Direct IDF Export Normalization](#direct-idf-export-normalization) for space-heating boiler loops. |
| 605 | `PlantLoop#setMaximumLoopFlowRate` | Yes | Yes | `resources/model.rb` |  |
| 606 | `PlantLoop#setName` | Yes | Yes | `resources/model.rb` |  |
| 607 | `PlantLoop#setPlantLoopVolume` | Yes | Yes | `resources/model.rb` |  |
| 608 | `PlantLoop#sizingPlant` | Yes | Yes | `resources/waterheater.rb` |  |
| 609 | `PlantLoop#supplyInletNode` | Yes | Yes | `resources/waterheater.rb` |  |
| 610 | `PlantLoop#supplyOutletNode` | Yes | Yes | `resources/waterheater.rb` |  |
| 611 | `PlantLoop.new` | Yes |  | `resources/model.rb` | Native constructor; the exported loop relies on [Direct IDF Export Normalization](#direct-idf-export-normalization) for operation schemes, demand-side endpoint branches, and boiler load distribution. |
| 612 | `PumpVariableSpeed#addToNode` | Yes | Yes | `resources/waterheater.rb` |  |
| 613 | `PumpVariableSpeed#setCoefficient1ofthePartLoadPerformanceCurve` | Yes | Yes | `resources/model.rb` |  |
| 614 | `PumpVariableSpeed#setCoefficient2ofthePartLoadPerformanceCurve` | Yes | Yes | `resources/model.rb` |  |
| 615 | `PumpVariableSpeed#setCoefficient3ofthePartLoadPerformanceCurve` | Yes | Yes | `resources/model.rb` |  |
| 616 | `PumpVariableSpeed#setCoefficient4ofthePartLoadPerformanceCurve` | Yes | Yes | `resources/model.rb` |  |
| 617 | `PumpVariableSpeed#setFractionofMotorInefficienciestoFluidStream` | Yes | Yes | `resources/model.rb` |  |
| 618 | `PumpVariableSpeed#setMinimumFlowRate` | Yes | Yes | `resources/model.rb` |  |
| 619 | `PumpVariableSpeed#setMotorEfficiency` | Yes | Yes | `resources/model.rb` |  |
| 620 | `PumpVariableSpeed#setName` | Yes | Yes | `resources/model.rb` |  |
| 621 | `PumpVariableSpeed#setPumpControlType` | Yes | Yes | `resources/model.rb` |  |
| 622 | `PumpVariableSpeed#setRatedFlowRate` | Yes | Yes | `resources/model.rb` |  |
| 623 | `PumpVariableSpeed#setRatedPowerConsumption` | Yes | Yes | `resources/model.rb` |  |
| 624 | `PumpVariableSpeed#setRatedPumpHead` | Yes | Yes | `resources/model.rb` |  |
| 625 | `PumpVariableSpeed.new` | Yes | Yes | `resources/model.rb` |  |
| 626 | `RunPeriod#getInt` | Yes | Yes | tests | Used by `test_epmodel.rb` to check the RunPeriod Begin/End Year written by `YearDescription#setCalendarYear`. |
| 627 | `RunPeriod#iddObject` | Yes | Yes | tests | Used by `test_epmodel.rb` to look up RunPeriod year field indices. |
| 628 | `RunPeriod#setBeginDayOfMonth` | Yes | Yes | `resources/simcontrols.rb` |  |
| 629 | `RunPeriod#setBeginMonth` | Yes | Yes | `resources/simcontrols.rb` |  |
| 630 | `RunPeriod#setEndDayOfMonth` | Yes | Yes | `resources/simcontrols.rb` |  |
| 631 | `RunPeriod#setEndMonth` | Yes | Yes | `resources/simcontrols.rb` |  |
| 632 | `RunPeriodControlDaylightSavingTime#endDate` | Yes | Yes | tests | Native; returns an `OpenStudio::Date` in the model's calendar year. Tests look the object up via `OpenStudio::Model::RunPeriodControlDaylightSavingTime.iddObjectType` rather than the `OS:` IDD name. |
| 633 | `RunPeriodControlDaylightSavingTime#setEndDate` | Yes | Yes | `resources/location.rb` |  |
| 634 | `RunPeriodControlDaylightSavingTime#setStartDate` | Yes | Yes | `resources/location.rb` |  |
| 635 | `RunPeriodControlDaylightSavingTime#startDate` | Yes | Yes | tests | Native; returns an `OpenStudio::Date` in the model's calendar year. Tests look the object up via `OpenStudio::Model::RunPeriodControlDaylightSavingTime.iddObjectType` rather than the `OS:` IDD name. |
| 636 | `Schedule#name` | Yes | Yes | `measure.rb` |  |
| 637 | `Schedule#remove` | Yes | Yes | `resources/waterheater.rb` |  |
| 638 | `Schedule#to_ScheduleRuleset` | Yes | Yes | `resources/constructions.rb` |  |
| 639 | `ScheduleConstant#name` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| 640 | `ScheduleConstant#setName` | Yes | Yes | `resources/model.rb` |  |
| 641 | `ScheduleConstant#setScheduleTypeLimits` | Yes | Yes | `resources/model.rb` |  |
| 642 | `ScheduleConstant#setValue` | Yes | Yes | `resources/model.rb` |  |
| 643 | `ScheduleConstant.new(model)` | Yes | Yes | `resources/model.rb` |  |
| 644 | `ScheduleDay#addValue` | Yes | Yes | `resources/model.rb` |  |
| 645 | `ScheduleDay#setName` | Yes | Yes | `resources/model.rb` |  |
| 646 | `ScheduleDay#times` | Yes | Yes | `resources/schedules.rb` |  |
| 647 | `ScheduleDay#values` | Yes | Yes | `resources/constructions.rb` |  |
| 648 | `ScheduleFile#setTranslateFileWithRelativePath` | Yes |  | `resources/model.rb` | Deprecated no-op as of 4.0.0 (Schedule:File is no longer translated) that logs a deprecation message per schedule, so `add_schedule_file` calls it only when `Version::UseEPModel` is false. The `ScheduleFile.new` shim keeps the relative file name instead. |
| 649 | `ScheduleFile.new(model, file_path)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Native constructor (from [OpenStudio#5640](https://github.com/NatLabRockies/OpenStudio/pull/5640)) raises unless it can find `file_path` directly. Constructor shim resolves a relative name through the native `Model#workflowJSON`'s `findFile`, matching OpenStudio 3.12, then restores the relative name with `setFileName` (which does not check existence) so the IDF references the CSV relative to the run directory, as the legacy ForwardTranslator does with `setTranslateFileWithRelativePath(true)`. Until #5640 is in every 4.0 build tested (e.g., the `os-4.0-dev-ems` build lacks it), the shim falls back to `ScheduleFile.new(model)` and adds `fileName`/`setFileName`, which write the `File Name` field. |
| 650 | `ScheduleRule#daySchedule` | Yes | Yes | `resources/model.rb` |  |
| 651 | `ScheduleRule#endDate` | Yes | Yes | tests | Native; returns the date in the model's calendar year. |
| 652 | `ScheduleRule#setApplyFriday` | Yes | Yes | `resources/model.rb` |  |
| 653 | `ScheduleRule#setApplyMonday` | Yes | Yes | `resources/model.rb` |  |
| 654 | `ScheduleRule#setApplySaturday` | Yes | Yes | `resources/model.rb` |  |
| 655 | `ScheduleRule#setApplySunday` | Yes | Yes | `resources/model.rb` |  |
| 656 | `ScheduleRule#setApplyThursday` | Yes | Yes | `resources/model.rb` |  |
| 657 | `ScheduleRule#setApplyTuesday` | Yes | Yes | `resources/model.rb` |  |
| 658 | `ScheduleRule#setApplyWednesday` | Yes | Yes | `resources/model.rb` |  |
| 659 | `ScheduleRule#setEndDate` | Yes | Yes | `resources/model.rb`, `resources/schedules.rb` |  |
| 660 | `ScheduleRule#setName` | Yes | Yes | `resources/model.rb` |  |
| 661 | `ScheduleRule#setStartDate` | Yes | Yes | `resources/model.rb` |  |
| 662 | `ScheduleRule#startDate` | Yes | Yes | tests | Native; returns the date in the model's calendar year. |
| 663 | `ScheduleRule.new(schedule)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Constructor shim assigns the ruleset's type limits to its day schedule when limits exist. |
| 664 | `ScheduleRuleset#defaultDaySchedule` | Yes | Yes | `resources/model.rb` |  |
| 665 | `ScheduleRuleset#getActiveRuleIndices` | Yes | Yes | `resources/schedules.rb` |  |
| 666 | `ScheduleRuleset#getDaySchedule(date)` | Yes | Yes | `resources/constructions.rb` | EPModel provides a single-date getter; OpenStudio 3.12 uses a date-range getter returning a collection. The resource branch keeps the API shapes explicit instead of adding a partial range-method override. |
| 667 | `ScheduleRuleset#getDaySchedules(start_date, end_date)` | Yes | Yes | `resources/constructions.rb` | Called only by the OpenStudio 3.12 branch; the EPModel branch uses `getDaySchedule(date)`. The native EPModel range getter returns the same day schedule (verified inside and outside a rule's date range), so the switch could be removed. |
| 668 | `ScheduleRuleset#name` | Yes | Yes | `resources/model.rb` |  |
| 669 | `ScheduleRuleset#scheduleRules` | Yes |  | tests, `resources/epmodel.rb` | EPModel returns a `ScheduleRuleVector`; shim returns an Array like OpenStudio 3.12 (callers subtract rule lists). |
| 670 | `ScheduleRuleset#setName` | Yes | Yes | `resources/model.rb` |  |
| 671 | `ScheduleRuleset#setScheduleTypeLimits` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Shim propagates type limits to the default, special, and rule day schedules; native EPModel only updates the ruleset. |
| 672 | `ScheduleRuleset.new(model)` | Yes | Yes | `resources/model.rb` |  |
| 673 | `ScheduleTypeLimits#name` | Yes | Yes | `resources/model.rb` |  |
| 674 | `ScheduleTypeLimits#setLowerLimitValue` | Yes | Yes | `resources/model.rb` |  |
| 675 | `ScheduleTypeLimits#setName` | Yes | Yes | `resources/model.rb` |  |
| 676 | `ScheduleTypeLimits#setNumericType` | Yes | Yes | `resources/model.rb` |  |
| 677 | `ScheduleTypeLimits#setUpperLimitValue` | Yes | Yes | `resources/model.rb` |  |
| 678 | `ScheduleTypeLimits.new(model)` | Yes | Yes | `resources/model.rb` |  |
| 679 | `SetpointManagerFollowGroundTemperature#addToNode(node)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel's native method rejects the plant supply outlet node; the shim first tries the native method, then assigns that node directly for this specific case. |
| 680 | `SetpointManagerScheduled#addToNode` | Yes | Yes | `resources/waterheater.rb` |  |
| 681 | `SetpointManagerScheduled#setSchedule(schedule)` | Yes | Yes | `resources/epmodel.rb` | Constructor compatibility shim assigns the schedule after creating the model-only object. |
| 682 | `SetpointManagerScheduled.new(model, schedule)` |  |  | `resources/waterheater.rb`, `resources/hvac.rb`, `resources/epmodel.rb` | EPModel constructor shim creates the manager with `model`, then calls `setSchedule(schedule)`; OpenStudio 3.12 uses the native overload. |
| 683 | `ShadingSurface#additionalProperties` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim reads neighbor azimuth and distance from process-local metadata. |
| 684 | `ShadingSurface#setVertices(vertices)` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim rewrites vertex extensible groups after transformation. |
| 685 | `ShadingSurface#vertices` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim reads vertex extensible groups. |
| 686 | `ShadingSurface.new(vertices, model)` |  |  | `resources/geometry.rb`, `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel has no ShadingSurface/ShadingSurfaceGroup and EnergyPlus has no shading group object; shim creates a `Shading:Building:Detailed` object (as the legacy ForwardTranslator does for building shading groups) and returns a façade with `name`, `setName`, `setShadingSurfaceGroup`, `vertices`, `setVertices`, and `additionalProperties`. |
| 687 | `ShadingSurfaceGroup#name` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the process-local group name. |
| 688 | `ShadingSurfaceGroup#shadingSurfaces` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the shading objects whose group id feature matches this group. |
| 689 | `ShadingSurfaceGroup#space` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Returns the space recorded by the `SubSurface#addOverhang` shim (remapped to the copied space by the `Model#addObjects` shim), or an empty optional for building shading groups. |
| 690 | `ShadingSurfaceGroup.new(model)` |  |  | `resources/geometry.rb`, `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel has no ShadingSurface/ShadingSurfaceGroup and EnergyPlus has no shading group object; shim returns a process-local group (name and id); surfaces store the group id as a feature, which the `Model#addObjects` shim copies. |
| 691 | `ShadowCalculation#setMaximumFiguresInShadowOverlapCalculations` | Yes | Yes | `resources/simcontrols.rb` |  |
| 692 | `ShadowCalculation#setShadingCalculationUpdateFrequency` | Yes | Yes | `resources/simcontrols.rb` |  |
| 693 | `SimpleGlazing#name` | Yes | Yes | `resources/model.rb` |  |
| 694 | `SimpleGlazing#setName` | Yes | Yes | `resources/model.rb` |  |
| 695 | `SimpleGlazing#setSolarHeatGainCoefficient` | Yes | Yes | `resources/model.rb` |  |
| 696 | `SimpleGlazing#setUFactor` | Yes | Yes | `resources/model.rb` |  |
| 697 | `SimpleGlazing#solarHeatGainCoefficient` | Yes | Yes | `resources/model.rb` |  |
| 698 | `SimpleGlazing#uFactor` | Yes | Yes | `resources/model.rb` |  |
| 699 | `SimpleGlazing.new(model)` | Yes | Yes | `resources/model.rb` |  |
| 700 | `SimulationControl#setRunSimulationforSizingPeriods` | Yes | Yes | `resources/simcontrols.rb` |  |
| 701 | `Site#setElevation` | Yes | Yes | `resources/location.rb` |  |
| 702 | `Site#setKeepSiteLocationInformation` | Yes | Yes | `resources/location.rb` |  |
| 703 | `Site#setLatitude` | Yes | Yes | `resources/location.rb` |  |
| 704 | `Site#setLongitude` | Yes | Yes | `resources/location.rb` |  |
| 705 | `Site#setName` | Yes | Yes | `resources/location.rb` |  |
| 706 | `Site#setTerrain` | Yes | Yes | `resources/airflow.rb` |  |
| 707 | `Site#setTimeZone` | Yes | Yes | `resources/location.rb` |  |
| 708 | `SiteGroundTemperatureDeep#resetAllMonths` |  |  | `resources/location.rb`, `resources/epmodel.rb` | Shares the `SiteGroundTemperatureShallow` helpers. |
| 709 | `SiteGroundTemperatureDeep#setAllMonthlyTemperatures` |  |  | `resources/location.rb`, `resources/epmodel.rb` | Shares the `SiteGroundTemperatureShallow` helpers. |
| 710 | `SiteGroundTemperatureShallow#resetAllMonths` |  |  | `resources/location.rb` | Compatibility helper delegates to native monthly reset methods. |
| 711 | `SiteGroundTemperatureShallow#setAllMonthlyTemperatures` |  |  | `resources/location.rb` | Compatibility helper delegates to native monthly setters. |
| 712 | `SiteWaterMainsTemperature#setAnnualAverageOutdoorAirTemperature` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| 713 | `SiteWaterMainsTemperature#setCalculationMethod` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| 714 | `SiteWaterMainsTemperature#setMaximumDifferenceInMonthlyAverageOutdoorAirTemperatures` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| 715 | `SizingPlant#setDesignLoopExitTemperature` | Yes | Yes | `resources/waterheater.rb` |  |
| 716 | `SizingPlant#setLoopDesignTemperatureDifference` | Yes | Yes | `resources/waterheater.rb` |  |
| 717 | `SolarCollectorFlatPlateWater#setSurface` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the `Surface Name` pointer (the surface can be a `ShadingSurface` façade). |
| 718 | `SolarCollectorIntegralCollectorStorage#setSolarCollectorPerformance` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel ICS collectors neither create nor expose their `IntegralCollectorStorageParameters` object; the getter shim creates and links one when missing, and the setter writes the pointer. |
| 719 | `SolarCollectorIntegralCollectorStorage#setSurface` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the `Surface Name` pointer (the surface can be a `ShadingSurface` façade). |
| 720 | `SolarCollectorIntegralCollectorStorage#solarCollectorPerformance` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel ICS collectors neither create nor expose their `IntegralCollectorStorageParameters` object; the getter shim creates and links one when missing, and the setter writes the pointer. |
| 721 | `Space#changeTransformation(transformation)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native method returns false. Part of the [virtual space transformation](#recurring-terms). Shim keeps building-coordinate geometry unchanged by re-expressing the relative vertices in the new transformation. |
| 722 | `Space#clone` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native method (inherited from `IdfObject`) copies only the Space and does not add it to the model. Shim clones the space with its surfaces and subsurfaces into the model, plus features and the virtual transformation; adjacent-surface references are not remapped. |
| 723 | `Space#floorArea` | Yes | Yes | `resources/constructions.rb` |  |
| 724 | `Space#multiplier` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim returns the thermal zone's multiplier, like OpenStudio 3.12. |
| 725 | `Space#name` | Yes | Yes | `resources/constructions.rb` |  |
| 726 | `Space#remove` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native methods remove only the object; shims also remove children like OpenStudio 3.x (a space's surfaces and interior partitions, a surface's subsurfaces). |
| 727 | `Space#setName` | Yes | Yes | `resources/geometry.rb` |  |
| 728 | `Space#setPartofTotalFloorArea(false)` |  |  | `resources/geometry.rb` | Missing EPModel method (EnergyPlus Space has no such field); called only by the OpenStudio 3.12 branch for unconditioned spaces. Under EPModel those spaces count toward total floor area in EnergyPlus. Remaining work: shim it through the EnergyPlus Zone `Part of Total Floor Area` field. |
| 729 | `Space#setSpaceType(space_type)` | Yes | Yes | `BuildResidentialHPXML/resources/geometry.rb` | Native; EPModel SpaceType is a `SpaceList`. |
| 730 | `Space#setThermalZone` | Yes | Yes | `resources/geometry.rb` |  |
| 731 | `Space#setTransformation(transformation)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native setter returns false and the getter is always identity. Part of the [virtual space transformation](#recurring-terms). |
| 732 | `Space#setVolume` | Yes | Yes | `resources/geometry.rb` |  |
| 733 | `Space#setXOrigin` |  |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| 734 | `Space#setYOrigin` |  |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| 735 | `Space#setZOrigin` |  |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| 736 | `Space#spaceType` | Yes | Yes | `BuildResidentialHPXML/resources/geometry.rb` | Native; EPModel SpaceType is a `SpaceList`. |
| 737 | `Space#surfaces` | Yes | Yes | `resources/airflow.rb` |  |
| 738 | `Space#thermalZone` | Yes | Yes | `resources/constructions.rb`, `resources/geometry.rb`, `resources/hvac.rb` |  |
| 739 | `Space#transformation` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native setter returns false and the getter is always identity. Part of the [virtual space transformation](#recurring-terms). |
| 740 | `Space#xOrigin` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| 741 | `Space#yOrigin` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| 742 | `Space#zOrigin` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| 743 | `Space.fromFloorPrint(polygon, height, model)` | Yes |  | `resources/geometry.rb`, `resources/airflow.rb`, `resources/epmodel.rb` | EPModel default-names new surfaces `Building Surface Detailed N`; shims name them `Surface N` (lowest unused N) like OpenStudio 3.12. The names appear in EnergyPlus output variable keys (`ReportSimulationOutput` `test_timeseries_energyplus_output_variables`), including `createAdjacentSurface` `<name> Reversed` copies made before the original is renamed. |
| 744 | `Space.new(model)` | Yes | Yes | `resources/geometry.rb` |  |
| 745 | `SpaceInfiltrationDesignFlowRate#name` | Yes | Yes | `resources/airflow.rb` |  |
| 746 | `SpaceInfiltrationDesignFlowRate#setAirChangesperHour` | Yes | Yes | `resources/model.rb` |  |
| 747 | `SpaceInfiltrationDesignFlowRate#setConstantTermCoefficient` | Yes | Yes | `resources/model.rb` |  |
| 748 | `SpaceInfiltrationDesignFlowRate#setName` | Yes | Yes | `resources/model.rb` |  |
| 749 | `SpaceInfiltrationDesignFlowRate#setSchedule` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims write the `Zone or ZoneList or Space or SpaceList Name` and `Schedule Name` object references. |
| 750 | `SpaceInfiltrationDesignFlowRate#setSpace` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims write the `Zone or ZoneList or Space or SpaceList Name` and `Schedule Name` object references. |
| 751 | `SpaceInfiltrationDesignFlowRate#setTemperatureTermCoefficient` | Yes | Yes | `resources/model.rb` |  |
| 752 | `SpaceInfiltrationDesignFlowRate#setVelocitySquaredTermCoefficient` | Yes | Yes | `resources/model.rb` |  |
| 753 | `SpaceInfiltrationDesignFlowRate#setVelocityTermCoefficient` | Yes | Yes | `resources/model.rb` |  |
| 754 | `SpaceInfiltrationDesignFlowRate#space` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shares the space-load `space` shim that resolves `Zone or ZoneList or Space or SpaceList Name`. |
| 755 | `SpaceInfiltrationDesignFlowRate.new` | Yes | Yes | `resources/model.rb` |  |
| 756 | `SpaceInfiltrationEffectiveLeakageArea#setSchedule(schedule)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Class-level shim writes the `Schedule Name` pointer. |
| 757 | `SpaceInfiltrationEffectiveLeakageArea#setSpace(space)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Class-level shim writes the space pointer to the `Zone or Space Name` field. |
| 758 | `SpaceInfiltrationEffectiveLeakageArea.new(model)` | Yes | Yes | `resources/model.rb` |  |
| 759 | `SpaceType#setStandardsSpaceType` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Shim keeps the standards space type as a process-local feature. |
| 760 | `SpaceType#standardsSpaceType` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Shim keeps the standards space type as a process-local feature. |
| 761 | `StandardOpaqueMaterial#conductivity` | Yes | Yes | `resources/model.rb` |  |
| 762 | `StandardOpaqueMaterial#density` | Yes | Yes | `resources/model.rb` |  |
| 763 | `StandardOpaqueMaterial#name` | Yes | Yes | `resources/model.rb` |  |
| 764 | `StandardOpaqueMaterial#roughness` | Yes | Yes | `resources/model.rb` |  |
| 765 | `StandardOpaqueMaterial#setConductivity` | Yes | Yes | `resources/model.rb` |  |
| 766 | `StandardOpaqueMaterial#setDensity` | Yes | Yes | `resources/model.rb` |  |
| 767 | `StandardOpaqueMaterial#setName` | Yes | Yes | `resources/model.rb` |  |
| 768 | `StandardOpaqueMaterial#setRoughness` | Yes | Yes | `resources/model.rb` |  |
| 769 | `StandardOpaqueMaterial#setSolarAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| 770 | `StandardOpaqueMaterial#setSpecificHeat` | Yes | Yes | `resources/model.rb` |  |
| 771 | `StandardOpaqueMaterial#setThermalAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| 772 | `StandardOpaqueMaterial#setThickness` | Yes | Yes | `resources/model.rb` |  |
| 773 | `StandardOpaqueMaterial#setVisibleAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| 774 | `StandardOpaqueMaterial#solarAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| 775 | `StandardOpaqueMaterial#specificHeat` | Yes | Yes | `resources/model.rb` |  |
| 776 | `StandardOpaqueMaterial#thermalAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| 777 | `StandardOpaqueMaterial#thickness` | Yes | Yes | `resources/model.rb` |  |
| 778 | `StandardOpaqueMaterial.new(model)` | Yes | Yes | `resources/model.rb` |  |
| 779 | `SubSurface#addOverhang(depth, offset)` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel APIs; shim ports the OpenStudio 3.12 algorithm, creating a `Shading:Zone:Detailed` object (base surface: the window's surface) in a process-local shading group that records the space and shaded subsurface. Space shading surfaces move with the virtual space transformation. |
| 780 | `SubSurface#setConstruction` | Yes | Yes | `resources/constructions.rb` |  |
| 781 | `SubSurface#setName` | Yes | Yes | `resources/geometry.rb` |  |
| 782 | `SubSurface#setSubSurfaceType` | Yes | Yes | `resources/geometry.rb` |  |
| 783 | `SubSurface#setSurface` | Yes | Yes | `resources/geometry.rb` |  |
| 784 | `SubSurface#setVertices` | Yes | Yes | `resources/geometry.rb` |  |
| 785 | `SubSurface#shadingSurfaceGroups` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel APIs; shim ports the OpenStudio 3.12 algorithm, creating a `Shading:Zone:Detailed` object (base surface: the window's surface) in a process-local shading group that records the space and shaded subsurface. Space shading surfaces move with the virtual space transformation. |
| 786 | `SubSurface#subSurfaceType` | Yes | Yes | `resources/epmodel.rb` | Validates allowed types in the incident-solar multiplier constructor shim. |
| 787 | `SubSurface#vertices` | Yes | Yes | `resources/geometry.rb` |  |
| 788 | `SubSurface.new(vertices, model)` | Yes | Yes | `BuildResidentialHPXML/resources/geometry.rb`, `resources/geometry.rb` | Native constructor applies the OpenStudio 3.x default type (`Skylight` or `FixedWindow` by tilt), which BuildResidentialHPXML relies on to identify skylights. |
| 789 | `SubSurfaceVector#each` | Yes | Yes | `resources/geometry.rb` |  |
| 790 | `SubSurfaceVector#to_ary` |  |  | `resources/epmodel.rb` | Converts the native vector to an Array for existing `Array#+` use in `geometry.rb`. |
| 791 | `SupplyAirflowRatioField.fromCoolingRatio(cooling_ratio)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the cooling ratio and leaves the heating ratio for that speed as `Autosize`. |
| 792 | `SupplyAirflowRatioField.new(heating_ratio, cooling_ratio)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the optional heating and cooling ratios for the unitary performance shim. |
| 793 | `Surface#<=>` | Yes | Yes | `resources/geometry.rb` |  |
| 794 | `Surface#adjacentFoundation` | Yes | Yes | `resources/constructions.rb`, `resources/geometry.rb`, tests |  |
| 795 | `Surface#adjacentSurface` | Yes | Yes | `resources/constructions.rb` |  |
| 796 | `Surface#construction` | Yes | Yes | `resources/constructions.rb` |  |
| 797 | `Surface#createAdjacentSurface` | Yes | Yes | `resources/geometry.rb`, `resources/model.rb` | Native method assigns the new surface the original's `reverseConstruction`. Unlike 3.12, the reverse doesn't follow later construction changes on the original surface. |
| 798 | `Surface#createSurfacePropertyExposedFoundationPerimeter` | Yes | Yes | `resources/constructions.rb` |  |
| 799 | `Surface#netArea` | Yes |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Native `PlanarSurface#netArea` returns the gross area without subtracting subsurfaces; shim subtracts each subsurface's `multiplier * grossArea`, matching OpenStudio 3.x. |
| 800 | `Surface#outsideBoundaryCondition` | Yes | Yes | `resources/geometry.rb` |  |
| 801 | `Surface#remove` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native methods remove only the object; shims also remove children like OpenStudio 3.x (a space's surfaces and interior partitions, a surface's subsurfaces). |
| 802 | `Surface#setAdjacentFoundation(foundation)` | Yes | Yes | `resources/constructions.rb` |  |
| 803 | `Surface#setConstruction` | Yes | Yes | `resources/constructions.rb` |  |
| 804 | `Surface#setName` | Yes | Yes | `resources/geometry.rb` |  |
| 805 | `Surface#setOutsideBoundaryCondition` | Yes | Yes | `resources/geometry.rb`, `resources/epmodel.rb` |  |
| 806 | `Surface#setSpace` | Yes | Yes | `resources/geometry.rb` |  |
| 807 | `Surface#setSunExposure` | Yes | Yes | `resources/geometry.rb` |  |
| 808 | `Surface#setSurfacePropertyOtherSideCoefficients(other_side_coefficients)` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Class-level shim sets the `Outside Boundary Condition Object` pointer and the `OtherSideCoefficients` boundary condition. |
| 809 | `Surface#setSurfaceType` | Yes |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | EPModel's IDD has no `RoofCeiling` key (only Floor, Wall, Ceiling, Roof) and rejects it; shim stores `RoofCeiling` as `Roof`, and the IDF export derives Roof or Ceiling from the boundary condition. |
| 810 | `Surface#setVertices` | Yes | Yes | `resources/geometry.rb` |  |
| 811 | `Surface#setWindExposure` | Yes | Yes | `resources/geometry.rb` |  |
| 812 | `Surface#splitSurfaceForSubSurfaces` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel API; shim ports the OpenStudio 3.x C++ algorithm using `Transformation.alignFace`, `joinAll`, `intersect`, `getArea`, and `pointInPolygon`. Vertex lists of the split surfaces can start at a different vertex than OpenStudio 3.x (same polygons). |
| 813 | `Surface#subSurfaces` | Yes | Yes | `resources/geometry.rb` |  |
| 814 | `Surface#surfaceType` | Yes |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Shim reports EPModel `Roof` and `Ceiling` as the legacy `RoofCeiling` type that resource code compares against. |
| 815 | `Surface#tilt` | Yes | Yes | `resources/constructions.rb` |  |
| 816 | `Surface#vertices` | Yes | Yes | `resources/geometry.rb` |  |
| 817 | `Surface.new(vertices, model)` | Yes |  | `resources/geometry.rb`, `resources/airflow.rb`, `resources/epmodel.rb` | EPModel default-names new surfaces `Building Surface Detailed N`; shims name them `Surface N` (lowest unused N) like OpenStudio 3.12. The names appear in EnergyPlus output variable keys (`ReportSimulationOutput` `test_timeseries_energyplus_output_variables`), including `createAdjacentSurface` `<name> Reversed` copies made before the original is renamed. |
| 818 | `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1` | Yes | Yes | `resources/airflow.rb` |  |
| 819 | `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1Location` | Yes | Yes | `resources/airflow.rb` |  |
| 820 | `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1Type` | Yes | Yes | `resources/airflow.rb` |  |
| 821 | `SurfacePropertyConvectionCoefficients.new(surface)` |  |  | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets the `Surface Name` reference. |
| 822 | `SurfacePropertyExposedFoundationPerimeter#surface` | Yes | Yes | tests |  |
| 823 | `SurfacePropertyIncidentSolarMultiplier#incidentSolarMultiplierSchedule` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the fields (returning the object, not an optional, like OpenStudio 3.12). |
| 824 | `SurfacePropertyIncidentSolarMultiplier#setIncidentSolarMultiplier` | Yes | Yes | `resources/epmodel.rb` | Sets the legacy constructor's default value of 1.0. |
| 825 | `SurfacePropertyIncidentSolarMultiplier#setIncidentSolarMultiplierSchedule` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | Compatibility shim writes the schedule reference. |
| 826 | `SurfacePropertyIncidentSolarMultiplier#setSubSurface` |  |  | `resources/epmodel.rb` | Compatibility shim writes the subsurface reference. |
| 827 | `SurfacePropertyIncidentSolarMultiplier#subSurface` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the fields (returning the object, not an optional, like OpenStudio 3.12). |
| 828 | `SurfacePropertyIncidentSolarMultiplier.new(subsurface)` |  |  | `resources/constructions.rb` | Constructor overload supplied by the compatibility shim. |
| 829 | `SurfacePropertyIncidentSolarMultiplier.new(model)` | Yes | Yes | `resources/epmodel.rb` | Native constructor used by the subsurface overload. |
| 830 | `SurfacePropertyOtherSideCoefficients#setConstantTemperatureSchedule(schedule)` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Class-level shim writes the `Constant Temperature Schedule Name` pointer. |
| 831 | `SurfacePropertyOtherSideCoefficients.new(model)` | Yes | Yes | `resources/geometry.rb` |  |
| 832 | `TableIndependentVariable#setExtrapolationMethod` | Yes | Yes | `resources/model.rb` |  |
| 833 | `TableIndependentVariable#setMaximumValue` | Yes | Yes | `resources/model.rb` |  |
| 834 | `TableIndependentVariable#setMinimumValue` | Yes | Yes | `resources/model.rb` |  |
| 835 | `TableIndependentVariable#setName` | Yes | Yes | `resources/model.rb` |  |
| 836 | `TableIndependentVariable#setValues` | Yes | Yes | `resources/model.rb` |  |
| 837 | `TableIndependentVariable.new` | Yes | Yes | `resources/model.rb` |  |
| 838 | `TableLookup#addIndependentVariable` | Yes | Yes | `resources/model.rb` |  |
| 839 | `TableLookup#independentVariables` | Yes | Yes | tests | Used by unit tests. Native; returns an Array of `TableIndependentVariable` (fixed by OpenStudio eee0232e8b, local `std::vector` instantiation). |
| 840 | `TableLookup#setMinimumOutput` | Yes | Yes | `resources/model.rb` |  |
| 841 | `TableLookup#setName` | Yes | Yes | `resources/model.rb` |  |
| 842 | `TableLookup#setOutputValues` | Yes | Yes | `resources/model.rb` |  |
| 843 | `TableLookup.new` | Yes | Yes | `resources/model.rb` |  |
| 844 | `ThermalZone#floorArea` |  |  | `ReportSimulationOutput/measure.rb`, `resources/epmodel.rb` | Shim sums the `floorArea` of spaces assigned to the zone, matching the legacy ThermalZone API. |
| 845 | `ThermalZone#isPlenum` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Shim checks return and supply plenum objects for a matching ThermalZone reference. |
| 846 | `ThermalZone#name` | Yes | Yes | `resources/hvac.rb` |  |
| 847 | `ThermalZone#returnAirModelObjects` | Yes | Yes | `resources/airflow.rb` |  |
| 848 | `ThermalZone#sequentialCoolingFractionSchedule(equipment)` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim delegates to the zone's `ZoneHVACEquipmentList` getters. |
| 849 | `ThermalZone#sequentialHeatingFractionSchedule(equipment)` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim delegates to the zone's `ZoneHVACEquipmentList` getters. |
| 850 | `ThermalZone#setMultiplier` | Yes | Yes | `resources/geometry.rb` |  |
| 851 | `ThermalZone#setName` | Yes | Yes | `resources/geometry.rb` |  |
| 852 | `ThermalZone#setReturnPlenum` | Yes | Yes | `resources/airflow.rb` |  |
| 853 | `ThermalZone#setSequentialCoolingFractionSchedule(equipment, schedule)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim resolves the zone's `ZoneHVACEquipmentConnections` and delegates to its native equipment-list setter. |
| 854 | `ThermalZone#setSequentialHeatingFractionSchedule(equipment, schedule)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim resolves the zone's `ZoneHVACEquipmentConnections` and delegates to its native equipment-list setter. |
| 855 | `ThermalZone#setThermostatSetpointDualSetpoint` | Yes | Yes | `resources/hvac.rb` |  |
| 856 | `ThermalZone#setVolume` | Yes | Yes | `resources/geometry.rb` |  |
| 857 | `ThermalZone#spaces` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim filters `Model#getSpaces` by the Space's typed ThermalZone reference. |
| 858 | `ThermalZone#thermostatSetpointDualSetpoint` | Yes | Yes | `resources/constructions.rb` |  |
| 859 | `ThermalZone#zoneMixing` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shim selects `Model#getZoneMixings` whose receiving or source zone reference is this zone, matching OpenStudio 3.x. |
| 860 | `ThermalZone.new(model)` | Yes | Yes | `resources/geometry.rb` |  |
| 861 | `ThermostatSetpointDualSetpoint#coolingSetpointTemperatureSchedule` | Yes | Yes | `resources/constructions.rb` |  |
| 862 | `ThermostatSetpointDualSetpoint#heatingSetpointTemperatureSchedule` | Yes | Yes | `resources/constructions.rb` |  |
| 863 | `ThermostatSetpointDualSetpoint#setCoolingSetpointTemperatureSchedule` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim propagates type limits inferred by the native thermostat setter to the ruleset's day schedules. |
| 864 | `ThermostatSetpointDualSetpoint#setHeatingSetpointTemperatureSchedule` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim propagates type limits inferred by the native thermostat setter to the ruleset's day schedules. |
| 865 | `ThermostatSetpointDualSetpoint#setName` | Yes | Yes | `resources/hvac.rb` |  |
| 866 | `ThermostatSetpointDualSetpoint#setTemperatureDifferenceBetweenCutoutAndSetpoint` | Yes | Yes | `resources/hvac.rb` |  |
| 867 | `ThermostatSetpointDualSetpoint.new(model)` | Yes | Yes | `resources/hvac.rb` |  |
| 868 | `Timestep#setNumberOfTimestepsPerHour` | Yes | Yes | `resources/simcontrols.rb` |  |
| 869 | `UnitarySystemPerformanceMultispeed#addSupplyAirflowRatioField(field)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade collects per-speed ratios for serialization into extensible groups. |
| 870 | `UnitarySystemPerformanceMultispeed#setSingleModeOperation(value)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the setting for serialization into the EnergyPlus object. |
| 871 | `UnitarySystemPerformanceMultispeed.new(model)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the mode and supply-airflow ratio fields; EPModel lacks this class. |
| 872 | `WaterHeaterHeatPumpWrappedCondenser.new(model, coil, tank, fan, setpoint_schedule, availability_schedule)` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim creates the wrapper and attaches the supplied components and schedules without constructing unused defaults. |
| 873 | `WaterHeaterMixed#addToNode(node)` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | When moving a tank from its own supply branch to another tank's outlet on the same loop, the shim removes the original branch before native insertion so no empty branch remains. Export normalization then synchronizes the preheat tank's outlet with the branch. |
| 874 | `WaterHeaterMixed#ambientTemperatureSchedule` | Yes | Yes | `resources/waterheater.rb` |  |
| 875 | `WaterHeaterMixed#heaterFuelType` | Yes | Yes | `resources/output.rb` |  |
| 876 | `WaterHeaterMixed#heaterMaximumCapacity` | Yes | Yes | `resources/output.rb` |  |
| 877 | `WaterHeaterMixed#name` | Yes | Yes | `resources/waterheater.rb` |  |
| 878 | `WaterHeaterMixed#setAmbientTemperatureIndicator` | Yes | Yes | `resources/waterheater.rb` | Works for indoor tanks; for `Outdoors`, [Direct IDF Export Normalization](#direct-idf-export-normalization) adds the outdoor air node the legacy ForwardTranslator declares. |
| 879 | `WaterHeaterMixed#setAmbientTemperatureThermalZone` | Yes | Yes | `resources/waterheater.rb` |  |
| 880 | `WaterHeaterMixed#setDeadbandTemperatureDifference` | Yes | Yes | `resources/waterheater.rb` |  |
| 881 | `WaterHeaterMixed#setHeaterControlType` | Yes | Yes | `resources/waterheater.rb` |  |
| 882 | `WaterHeaterMixed#setHeaterFuelType` | Yes | Yes | `resources/waterheater.rb` |  |
| 883 | `WaterHeaterMixed#setHeaterMaximumCapacity` | Yes | Yes | `resources/waterheater.rb` |  |
| 884 | `WaterHeaterMixed#setHeaterMinimumCapacity` | Yes | Yes | `resources/waterheater.rb` |  |
| 885 | `WaterHeaterMixed#setHeaterThermalEfficiency` | Yes | Yes | `resources/waterheater.rb` |  |
| 886 | `WaterHeaterMixed#setMaximumTemperatureLimit` | Yes | Yes | `resources/waterheater.rb` |  |
| 887 | `WaterHeaterMixed#setName` | Yes | Yes | `resources/waterheater.rb` |  |
| 888 | `WaterHeaterMixed#setOffCycleLossCoefficienttoAmbientTemperature` | Yes | Yes | `resources/waterheater.rb` |  |
| 889 | `WaterHeaterMixed#setOffCycleLossFractiontoThermalZone` | Yes | Yes | `resources/waterheater.rb` |  |
| 890 | `WaterHeaterMixed#setOffCycleParasiticFuelConsumptionRate` | Yes | Yes | `resources/waterheater.rb` |  |
| 891 | `WaterHeaterMixed#setOffCycleParasiticFuelType` | Yes | Yes | `resources/waterheater.rb` |  |
| 892 | `WaterHeaterMixed#setOffCycleParasiticHeatFractiontoTank` | Yes | Yes | `resources/waterheater.rb` |  |
| 893 | `WaterHeaterMixed#setOnCycleLossCoefficienttoAmbientTemperature` | Yes | Yes | `resources/waterheater.rb` |  |
| 894 | `WaterHeaterMixed#setOnCycleLossFractiontoThermalZone` | Yes | Yes | `resources/waterheater.rb` |  |
| 895 | `WaterHeaterMixed#setOnCycleParasiticFuelConsumptionRate` | Yes | Yes | `resources/waterheater.rb` |  |
| 896 | `WaterHeaterMixed#setOnCycleParasiticFuelType` | Yes | Yes | `resources/waterheater.rb` |  |
| 897 | `WaterHeaterMixed#setOnCycleParasiticHeatFractiontoTank` | Yes | Yes | `resources/waterheater.rb` |  |
| 898 | `WaterHeaterMixed#setpointTemperatureSchedule` | Yes | Yes | `resources/waterheater.rb` |  |
| 899 | `WaterHeaterMixed#setSetpointTemperatureSchedule` | Yes | Yes | `resources/waterheater.rb` |  |
| 900 | `WaterHeaterMixed#setTankVolume` | Yes | Yes | `resources/waterheater.rb` |  |
| 901 | `WaterHeaterMixed.new` | Yes | Yes | `resources/waterheater.rb` |  |
| 902 | `WaterHeaterStratified#addToNode(node)` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | When moving a tank from its own supply branch to another tank's outlet on the same loop, the shim removes the original branch before native insertion so no empty branch remains. Export normalization then synchronizes the preheat tank's outlet with the branch. |
| 903 | `WaterHeaterStratified#heater1SetpointTemperatureSchedule` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim unwraps the native optional to match the legacy schedule getter. |
| 904 | `WaterHeaterStratified#heater2SetpointTemperatureSchedule` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim unwraps the native optional to match the legacy schedule getter. |
| 905 | `WaterUseConnections#addWaterUseEquipment` | Yes | Yes | `resources/model.rb` |  |
| 906 | `WaterUseConnections#waterUseEquipment` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | The native vector is not iterable from Ruby. The override resolves each equipment reference at group-local field index 0, not the parent field index, so the combi source-pump EMS includes water draws. |
| 907 | `WaterUseConnections.new` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| 908 | `WaterUseEquipment#endUseSubcategory` | Yes | Yes | `resources/output.rb` |  |
| 909 | `WaterUseEquipment#flowRateFractionSchedule` | Yes | Yes | `resources/waterheater.rb` |  |
| 910 | `WaterUseEquipment#multiplier` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EnergyPlus `WaterUse:Equipment` has no multiplier field and HPXML sets none, so the shim returns OpenStudio 3.12's default of 1. |
| 911 | `WaterUseEquipment#setFlowRateFractionSchedule(schedule)` | Yes | Yes | `resources/model.rb` | Native; supplies legacy `Fractional` type limits to schedules without them. |
| 912 | `WaterUseEquipment#setName` | Yes | Yes | `resources/model.rb` |  |
| 913 | `WaterUseEquipment#targetTemperatureSchedule` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim resolves the target-temperature schedule pointer. An unset pointer returns an empty optional, preserving the combi EMS fallback to the heater setpoint schedule. |
| 914 | `WaterUseEquipment#waterUseEquipmentDefinition` |  |  | `resources/epmodel.rb`, `resources/output.rb` | EPModel WaterUseEquipment carries the definition fields (EnergyPlus has no `WaterUse:Equipment` definition object), so the shim returns the object itself. |
| 915 | `WaterUseEquipment.new(definition)` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims return the underlying EPModel object held by the definition façade. |
| 916 | `WaterUseEquipmentDefinition#setEndUseSubcategory` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 917 | `WaterUseEquipmentDefinition#setName` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 918 | `WaterUseEquipmentDefinition#setPeakFlowRate` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 919 | `WaterUseEquipmentDefinition#setTargetTemperatureSchedule` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 920 | `WaterUseEquipmentDefinition.new(model)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| 921 | `WeatherFile.setWeatherFile(model, epw_file)` |  |  | `resources/location.rb`, `BuildResidentialHPXML/measure.rb` | Called only when `Version::UseEPModel` is false. For EPModel, `meta_measure.rb` retains the EPW path through runner reset and passes it to EnergyPlus with `-w`. |
| 922 | `YearDescription#assumedYear` | Yes | Yes | `resources/schedules.rb`, tests | Native; 2009 when no calendar year is set. |
| 923 | `YearDescription#calendarYear` | Yes | Yes | `resources/schedules.rb`, tests |  |
| 924 | `YearDescription#setCalendarYear` | Yes | Yes | `resources/location.rb` | Native; also sets the RunPeriod End Year (the next year if the run period wraps) and the start day of week from the begin date, so `Location.apply_year` no longer needs a `Version::UseEPModel` branch. |
| 925 | `ZoneCapacitanceMultiplierResearchSpecial#setHumidityCapacityMultiplier` | Yes | Yes | `resources/simcontrols.rb` |  |
| 926 | `ZoneCapacitanceMultiplierResearchSpecial#setTemperatureCapacityMultiplier` | Yes | Yes | `resources/simcontrols.rb` |  |
| 927 | `ZoneHVACBaseboardConvectiveElectric#efficiency` | Yes |  | tests, `resources/epmodel.rb` | EPModel returns an `OptionalDouble`; shim returns a double (EnergyPlus default 1.0) as 3.12 does. |
| 928 | `ZoneHVACBaseboardConvectiveWater#addToThermalZone` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Called by `add_baseboard_coil_to_plant_loop` under EPModel, before the coil is added to the plant loop (see `PlantLoop#addDemandBranchForComponent`). |
| 929 | `ZoneHVACBaseboardConvectiveWater#heatingCoil` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores the baseboard coil as a transient child, so the EPModel branch attaches the baseboard to the zone before adding its child coil to the plant loop. The legacy branch continues attaching the original coil object. |
| 930 | `ZoneHVACDehumidifierDX#setAvailabilitySchedule(schedule)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel's native setter does not preserve the schedule pointer; a class-level override writes the `Availability Schedule Name` pointer directly. |
| 931 | `ZoneHVACFourPipeFanCoil.new(model, schedule, fan, cooling_coil, heating_coil)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim calls EPModel's model-only constructor, then sets the availability schedule, supply fan, cooling coil, and heating coil. EPModel creates the fan coil's `OutdoorAir:Mixer` and declares its OA node in an `OutdoorAir:NodeList`, which needs [rename tracking](#recurring-terms); otherwise [unit merging](#recurring-terms) leaves the entry stale and EnergyPlus reports a severe node connection error. OpenStudio 3.12 creates the list during forward translation, after renaming. |
| 932 | `ZoneMixing#name` | Yes | Yes | `resources/airflow.rb` |  |
| 933 | `ZoneMixing#setName` | Yes | Yes | `resources/airflow.rb` |  |
| 934 | `ZoneMixing#setSourceZone(zone)` |  |  | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets `Zone or Space Name`, and the setter writes `Source Zone or Space Name`. Unlike 3.12 (which assigns `alwaysOnContinuousSchedule`), the EPModel `Schedule Name` is left blank, which EnergyPlus treats as always on; the flow rate is EMS-actuated either way. |
| 935 | `ZoneMixing.new(zone)` |  |  | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets `Zone or Space Name`, and the setter writes `Source Zone or Space Name`. Unlike 3.12 (which assigns `alwaysOnContinuousSchedule`), the EPModel `Schedule Name` is left blank, which EnergyPlus treats as always on; the flow rate is EMS-actuated either way. |
