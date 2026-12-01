# EPModel Compatibility TODOs

Objective: run OpenStudio-HPXML on the OpenStudio 4.0 EPModel API with simulation results equivalent to the OpenStudio 3.12 workflow, without breaking the 3.12 workflow.

- `Version::UseEPModel` selects the temporary OpenStudio 4.0 EPModel path when `OpenStudio::EPModel` is present; when false, retain the OpenStudio 3.12 workflow.
- A shim is Ruby compatibility code in `resources/epmodel.rb` that lets existing resource code work around an EPModel API gap using available EPModel APIs. For example, `Surface#setAdjacentFoundation` writes the foundation pointer and boundary-condition field.
- Keep shims in `resources/epmodel.rb` and preserve existing resource calls whenever possible. When EPModel lacks a constructor, provide a compatible class-level `.new` implementation under the expected namespace; if the returned object needs downstream behavior EPModel also lacks, override that method there as well.
- `resources/epmodel.rb` is organized into sections: shared helpers and process-local state; geometry; internal loads and zones; schedules, calendar, site, and workflow; HVAC; plant loops and water heating; electric load centers; EMS and output objects; model-level getters, cloning, and `Model#addObjects`; and direct IDF export normalization. Add a shim to its section, and any handle-keyed state to the state block at the top. For simple field accessors, use the shared helpers instead of writing each method: `define_pointer_setters` and `define_target_getters` (object reference fields), `push_extensible_group`, and `expose_classes` (compatibility classes under `OpenStudio::Model`).
- Do not add a resource-level `Version::UseEPModel` switch merely to work around a missing API. Use resource-level switches only when EPModel requires a genuinely different algorithm or call sequence.
- Record each EPModel API gap and its current workaround in the relevant section of this TODO.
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
- Adds missing EMS global declarations referenced by `EnergyManagementSystem:OutputVariable`, except when the name already belongs to a global variable or actuator.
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

**Coverage** of the 940 API methods in the table:

- **Native EPModel?:** 660 (70.2%)
- **Works As-Is?:** 572 (60.9%)

Recount after editing the table:

```bash
awk -F'|' '/^\| `/ { n++; if ($3 ~ /Yes/) a++; if ($4 ~ /Yes/) w++ } END { printf "Native: %d of %d (%.1f%%); Works As-Is: %d of %d (%.1f%%)\n", a, n, 100 * a / n, w, n, 100 * w / n }' EPModel-TODO.md
```

OpenStudio Model API calls made by resource code (outside `resources/epmodel.rb`). Every call made during a full `workflow/sample_files/base.xml` run under EPModel is listed (traced with a Ruby `TracePoint`); calls made only by other samples are listed where they needed a shim or workaround, so working native calls specific to other samples may be missing.
**Native EPModel?** is `Yes` when EPModel provides the listed method or overload. A blank includes APIs that are missing and calls used only by the OpenStudio 3.12 branch, such as `WeatherFile.setWeatherFile`.
**Works As-Is?** is `Yes` when the observed use of the native call needs no shim or workaround. A blank means the call is not native, needs a workaround, or has not been verified without one. A native call used by another method's shim can still work as-is.
**Remaining Work / Current Handling** records the workaround in place; a workaround does not resolve the underlying SDK gap, so keep the remaining work visible alongside it.
This is an observed-call list, not a complete EPModel API inventory. Ruby core methods, comparison operators, and constructors' internal `initialize` calls are omitted; casts are listed once per target class as `ModelObject#to_<Class>`, and per-class `additionalProperties` calls fall under `ModelObject#additionalProperties`. Calls made only by the OpenStudio 3.12 branch of a resource-level `Version::UseEPModel` switch are listed too, so each switch's gap stays visible.

| API Method Called | Native EPModel? | Works As-Is? | File location | Remaining Work / Current Handling |
| --- | --- | --- | --- | --- |
| `AdditionalProperties#getFeatureAsBoolean` |  |  | `resources/epmodel.rb`, `resources/output.rb`, `ReportSimulationOutput/measure.rb` | Process-local metadata adapter. |
| `AdditionalProperties#getFeatureAsDouble` |  |  | `resources/epmodel.rb` | Process-local metadata adapter. |
| `AdditionalProperties#getFeatureAsInteger` |  |  | `resources/epmodel.rb` | Process-local metadata adapter. |
| `AdditionalProperties#getFeatureAsString` |  |  | `resources/epmodel.rb` | Process-local metadata adapter. |
| `AdditionalProperties#setFeature` |  |  | `resources/epmodel.rb` | Process-local, handle-keyed metadata; not serialized. The `clone`, `Space#clone`, `splitSurfaceForSubSurfaces`, and `Model#addObjects` shims copy features to the new handles. |
| `AirLoopHVAC#addBranchForZone(zone, terminal)` | Yes |  | `resources/epmodel.rb` | Native EPModel branch operation delegated to by the legacy-name shim. EPModel removes any `ZoneHVACIdealLoadsAirSystem` from the zone (its port of OpenStudio 3.x clearing the legacy `ThermalZone` `useIdealAirLoads` flag), dropping the ideal air system that serves the unconditioned load fraction (e.g., `base-hvac-room-ac-only-partial-conditioning.xml` cooling unmet hours). Shim detaches those systems before the native call, then re-adds them and restores their cooling/heating priorities and sequential fraction schedules. |
| `AirLoopHVAC#demandInletNode` | Yes | Yes | `resources/airflow.rb` |  |
| `AirLoopHVAC#multiAddBranchForZone(zone, terminal)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to EPModel's `addBranchForZone(zone, terminal)`, matching the legacy overload's zone/terminal branch attachment. |
| `AirLoopHVAC#name` | Yes | Yes | `resources/airflow.rb` |  |
| `AirLoopHVAC#setAvailabilitySchedule` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVAC#setDesignSupplyAirFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVAC#setName` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVAC#supplyComponents` | Yes | Yes | `resources/airflow.rb` |  |
| `AirLoopHVAC#supplyFan` | Yes | Yes | `resources/airflow.rb` |  |
| `AirLoopHVAC#supplyInletNode` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVAC#zoneMixer` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVAC#zoneSplitter` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVAC.new(model)` | Yes |  | `resources/hvac.rb`, `resources/model.rb`, `resources/epmodel.rb` | EPModel constructors create an unnamed `Schedule:Constant` as the availability schedule, orphaned once a real schedule is set (some other setters, e.g. the water heater ones, do clean up their replaced defaults). Constructor shim defaults to `alwaysOnDiscreteSchedule` as 3.12 does and removes the placeholder, so in-model `ScheduleConstant` counts match 3.12 (`tests/test_schedules.rb`). |
| `AirLoopHVACOutdoorAirSystem.new(model, controller)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native constructor takes only the model and creates a default `ControllerOutdoorAir`; shim sets the given controller and removes the orphaned default, which EnergyPlus rejects without nodes. EPModel also declares the outboard OA node in an `OutdoorAir:NodeList`, which needs [rename tracking](#recurring-terms); otherwise EnergyPlus warns that the `Controller:OutdoorAir` actuator node is not an outdoor air node (e.g., evaporative cooler `-10x` runs). |
| `AirLoopHVACUnitarySystem#addToNode` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#designSpecificationMultispeedObject` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim finds the `UnitarySystemPerformance:Multispeed` written by the setter shim and returns it as the `UnitarySystemPerformanceMultispeed` façade, whose `supplyAirflowRatioFields` report `heatingRatio`/`coolingRatio` as `OptionalDouble`s (empty for `Autosize`). |
| `AirLoopHVACUnitarySystem#setAvailabilitySchedule` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setControllingZoneorThermostatLocation` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setCoolingCoil` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setDesignSpecificationMultispeedObject(performance)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level override creates an EnergyPlus `UnitarySystemPerformance:Multispeed` object with speed counts, mode, no-load ratio, and per-speed ratios, then sets the unitary's object type and name references. Missing per-speed ratios are written as `Autosize`. |
| `AirLoopHVACUnitarySystem#setFanPlacement` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setHeatingCoil` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setMaximumSupplyAirTemperature` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setName` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setSupplyAirFanOperatingModeSchedule` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setSupplyAirFlowRateDuringCoolingOperation` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setSupplyAirFlowRateDuringHeatingOperation` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setSupplyAirFlowRateWhenNoCoolingorHeatingisRequired` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#setSupplyFan` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACUnitarySystem#supplyFan` | Yes | Yes | `resources/airflow.rb` |  |
| `AirLoopHVACUnitarySystem.new` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACZoneMixer#setName` | Yes | Yes | `resources/hvac.rb` |  |
| `AirLoopHVACZoneSplitter#setName` | Yes | Yes | `resources/hvac.rb` |  |
| `AirTerminalSingleDuctConstantVolumeNoReheat#setMaximumAirFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| `AirTerminalSingleDuctConstantVolumeNoReheat#setName` | Yes | Yes | `resources/hvac.rb` |  |
| `AirTerminalSingleDuctUncontrolled.new(model, schedule)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim returns the native `AirTerminalSingleDuctConstantVolumeNoReheat`, matching the legacy IDF. The previous VAV substitute caused HVAC iteration-limit warnings and increased unmet cooling in the variable-speed desuperheater sample. Explicit VAV terminals are unchanged. |
| `AvailabilityManagerDifferentialThermostat#setColdNode` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the node fields. |
| `AvailabilityManagerDifferentialThermostat#setHotNode` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the node fields. |
| `BoilerHotWater#plantLoop` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | The EPModel optional is empty for the indirect-DHW boiler. EPModel resolves its plant loop by searching plant-loop supply components; OpenStudio 3.12 retains the native relationship. |
| `CoilCoolingDXMultiSpeed#addStage(stage)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim writes the cooling stage fields to an extensible group and updates `Number of Speeds` once the second stage is added, as required by the IDD minimum. |
| `CoilCoolingDXMultiSpeed#stages` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim returns the cooling StageData façades recorded by `addStage`; this supports latent-degradation EMS and airflow checks. The list is process-local and is not reconstructed after model reload, clone, or `Model#addObjects` (EMS setup runs before `merge_unit_models`). |
| `CoilCoolingDXMultiSpeedStageData#energyInputRatioFunctionofFlowFractionCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData#energyInputRatioFunctionofTemperatureCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData#grossRatedCoolingCOP` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData#grossRatedSensibleHeatRatio` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData#grossRatedTotalCoolingCapacity` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData#partLoadFractionCorrelationCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData#ratedAirFlowRate` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData#totalCoolingCapacityFunctionofFlowFractionCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData#totalCoolingCapacityFunctionofTemperatureCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilCoolingDXMultiSpeedStageData.new(model, ...)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel lacks the cooling StageData class; a compatibility class under the legacy namespace collects the existing setter calls for the `addStage` shim. |
| `CoilCoolingDXSingleSpeed#name` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setCondenserType` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setCrankcaseHeaterCapacity` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setLatentCapacityTimeConstant` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setMaximumCyclingRate` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setName` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setNominalTimeForCondensateRemovalToBegin` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setRatedAirFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setRatedCOP` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setRatedSensibleHeatRatio` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setRatedTotalCoolingCapacity` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed#setRatioOfInitialMoistureEvaporationRateAndSteadyStateLatentCapacity` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingDXSingleSpeed.new` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Uses the same ordered, read-only IDF group access as the heating coil override for rated flows and airflow curves. |
| `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedCoolingCOP` |  |  | `tests/test_hvac.rb`, `resources/epmodel.rb` | Used by unit tests. The speed façade returned by the `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` shim reads them from the speed's extensible group. |
| `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedTotalCoolingCapacity` |  |  | `tests/test_hvac.rb`, `resources/epmodel.rb` | Used by unit tests. The speed façade returned by the `CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` shim reads them from the speed's extensible group. |
| `CoilHeatingDXMultiSpeed#addStage(stage)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim writes the heating stage fields to an extensible group and updates `Number of Speeds` once the second stage is added, as required by the IDD minimum. |
| `CoilHeatingDXMultiSpeed#stages` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim returns the heating StageData façades recorded by `addStage`; this supports backup staging and airflow checks. The list is process-local and is not reconstructed after model reload, clone, or `Model#addObjects` (EMS setup runs before `merge_unit_models`). |
| `CoilHeatingDXMultiSpeedStageData#energyInputRatioFunctionofFlowFractionCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilHeatingDXMultiSpeedStageData#energyInputRatioFunctionofTemperatureCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilHeatingDXMultiSpeedStageData#grossRatedHeatingCapacity` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilHeatingDXMultiSpeedStageData#grossRatedHeatingCOP` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilHeatingDXMultiSpeedStageData#heatingCapacityFunctionofFlowFractionCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilHeatingDXMultiSpeedStageData#heatingCapacityFunctionofTemperatureCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilHeatingDXMultiSpeedStageData#partLoadFractionCorrelationCurve` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilHeatingDXMultiSpeedStageData#ratedAirFlowRate` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Stage data façades keep the six performance curve objects (OpenStudio 3.12 constructor order) and return capacity, EIR, and part-load curves, `grossRatedCoolingCOP` / `grossRatedHeatingCOP` (Float), and `grossRatedSensibleHeatRatio` (optional double) for the multi-speed EMS programs. |
| `CoilHeatingDXMultiSpeedStageData.new(model, ...)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel lacks the heating StageData class; a compatibility class under the legacy namespace collects the existing setter calls for the `addStage` shim. |
| `CoilHeatingElectricMultiStage#addStage` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| `CoilHeatingElectricMultiStage#stages` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| `CoilHeatingElectricMultiStageStageData.new(model)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores stages as (efficiency, nominal capacity) extensible groups with `Number of Stages`, and has no stage data class; shims provide a stage data façade (`nominalCapacity` optional double, `efficiency` Float), append groups, and read stages back. |
| `CoilHeatingGas#fuelType` | Yes | Yes | `resources/output.rb` |  |
| `CoilHeatingGas#name` | Yes | Yes | `resources/hvac.rb` |  |
| `CoilHeatingGas#setFuelType` | Yes | Yes | `resources/model.rb` |  |
| `CoilHeatingGas#setGasBurnerEfficiency` | Yes | Yes | `resources/model.rb` |  |
| `CoilHeatingGas#setName` | Yes | Yes | `resources/model.rb` |  |
| `CoilHeatingGas#setNominalCapacity` | Yes | Yes | `resources/model.rb` |  |
| `CoilHeatingGas#setOffCycleParasiticGasLoad` | Yes | Yes | `resources/model.rb` |  |
| `CoilHeatingGas#setOnCycleParasiticElectricLoad` | Yes | Yes | `resources/model.rb` |  |
| `CoilHeatingGas.new` | Yes | Yes | `resources/model.rb` |  |
| `CoilHeatingWaterBaseboard.new(model)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Native constructor leaves the required `Heating Design Capacity Per Floor Area` and `Fraction of Autosized Heating Design Capacity` fields blank, so `ZoneHVACBaseboardConvectiveWater.new` (whose `setHeatingCoil` copies them from the given coil) logs `BOOST_ASSERT`s that fail the run.log check (e.g., `base-hvac-multiple.xml`). Shim initializes them to 0.0 and 0.8, as OpenStudio 3.12's constructor does. |
| `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native getter segfaults during ground-loop pump EMS setup. The override reads rated flows and airflow curve references directly from the ordered IDF groups instead of materializing transient SpeedData objects. |
| `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedHeatingCapacity` |  |  | `tests/test_hvac.rb`, `resources/epmodel.rb` | Used by unit tests. The speed façade returned by the `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` shim reads them from the speed's extensible group. |
| `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFitSpeedData#referenceUnitGrossRatedHeatingCOP` |  |  | `tests/test_hvac.rb`, `resources/epmodel.rb` | Used by unit tests. The speed façade returned by the `CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit#speeds` shim reads them from the speed's extensible group. |
| `CoilWaterHeatingDesuperheater#addToHeatRejectionTarget(tank)` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim attaches the tank and connects a pair of nodes between the coil and the tank's source side. |
| `CoilWaterHeatingDesuperheater#heatRejectionTarget` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim returns the `Tank Name` target. |
| `CoilWaterHeatingDesuperheater#setHeatingSource(coil)` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Native setter writes the source pointer; shim also sets the EnergyPlus object type. |
| `Construction#name` | Yes | Yes | `resources/airflow.rb` |  |
| `Construction#reverseConstruction` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | Missing EPModel method, used to assign interzone surfaces the reverse construction. Like OpenStudio 3.12, the shim returns the construction itself when its layers are symmetric, else an existing construction with the reversed layers, else a new `<name> Reversed`. The `Surface#createAdjacentSurface` shim uses it too. |
| `Construction#setLayers` | Yes | Yes | `resources/model.rb` |  |
| `Construction#setName` | Yes | Yes | `resources/model.rb` |  |
| `Construction.new(model)` | Yes | Yes | `resources/model.rb` |  |
| `ConstructionBase#uFactor(film_resistance)` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | Missing EPModel method, used by `check_surface_assembly_rvalue` to verify construction R-values against HPXML assembly R-values. Shim returns 1 / (film resistance + the layers' thermal resistances) for opaque layered constructions, the glazing U-factor for a single simple glazing layer, and an empty optional otherwise, matching OpenStudio 3.12. |
| `ControllerOutdoorAir#setMinimumFractionofOutdoorAirSchedule(schedule)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native setter rejects schedules with discrete `OnOff` type limits (e.g., `alwaysOnDiscreteSchedule`, which makes evaporative cooler loops 100% outdoor air); OpenStudio 3.12 and EnergyPlus accept them. Because the rejected call logs `Cannot set the minimum fraction of outdoor air schedule because its schedule type limits are incompatible.` (failing the run.log check), the shim writes the field pointer directly for schedules with `Discrete` numeric type limits and calls the native setter otherwise. Without it, evaporative cooler results differed substantially (e.g., 4x cooling fan energy, 138 unmet hours). |
| `ConvergenceLimits#setMaximumHVACIterations` | Yes | Yes | `resources/simcontrols.rb` |  |
| `ConvergenceLimits#setMinimumSystemTimestep` | Yes | Yes | `resources/simcontrols.rb` |  |
| `CurveQuadratic#setCoefficient1Constant` | Yes | Yes | `resources/model.rb` |  |
| `CurveQuadratic#setCoefficient2x` | Yes | Yes | `resources/model.rb` |  |
| `CurveQuadratic#setCoefficient3xPOW2` | Yes | Yes | `resources/model.rb` |  |
| `CurveQuadratic#setMaximumCurveOutput` | Yes | Yes | `resources/model.rb` |  |
| `CurveQuadratic#setMaximumValueofx` | Yes | Yes | `resources/model.rb` |  |
| `CurveQuadratic#setMinimumCurveOutput` | Yes | Yes | `resources/model.rb` |  |
| `CurveQuadratic#setMinimumValueofx` | Yes | Yes | `resources/model.rb` |  |
| `CurveQuadratic#setName` | Yes | Yes | `resources/model.rb` |  |
| `CurveQuadratic.new` | Yes | Yes | `resources/model.rb` |  |
| `ElectricEquipment#definition` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel objects carry the definition fields, so shims return the object itself; `to_OtherEquipmentDefinition` / `to_ElectricEquipmentDefinition` return it wrapped in an optional-like object (the inherited SWIG casts call module functions EPModel lacks). |
| `ElectricEquipment#electricEquipmentDefinition` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel objects carry the definition fields, so shims return the object itself; `to_OtherEquipmentDefinition` / `to_ElectricEquipmentDefinition` return it wrapped in an optional-like object (the inherited SWIG casts call module functions EPModel lacks). |
| `ElectricEquipment#endUseSubcategory` | Yes | Yes | `resources/output.rb` |  |
| `ElectricEquipment#multiplier` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EnergyPlus space loads have no multiplier field and HPXML sets none, so shims return OpenStudio 3.12's default of 1. |
| `ElectricEquipment#name` | Yes | Yes | `resources/airflow.rb` |  |
| `ElectricEquipment#schedule` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the schedule fields. |
| `ElectricEquipment#setEndUseSubcategory` | Yes | Yes | `resources/model.rb` |  |
| `ElectricEquipment#setFractionLatent` | Yes | Yes | `resources/model.rb` |  |
| `ElectricEquipment#setFractionLost` | Yes | Yes | `resources/model.rb` |  |
| `ElectricEquipment#setFractionRadiant` | Yes | Yes | `resources/model.rb` |  |
| `ElectricEquipment#setName` | Yes | Yes | `resources/model.rb` |  |
| `ElectricEquipment#setSchedule(schedule)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim writes the `Schedule Name` object reference and supplies the legacy `Fractional` type limits when the schedule has none. |
| `ElectricEquipment#setSpace(space)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim writes the `Zone or ZoneList or Space or SpaceList Name` object reference. |
| `ElectricEquipment#space` |  |  | `resources/epmodel.rb`, `resources/output.rb` | Used by `--add-component-loads`. Shares the space-load `space` shim that resolves `Zone or ZoneList or Space or SpaceList Name`. |
| `ElectricEquipment.new(model)` | Yes | Yes | `resources/epmodel.rb` | Creates the object held by the ElectricEquipmentDefinition façade. |
| `ElectricEquipment.new(definition)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim returns the underlying EPModel ElectricEquipment object held by the definition façade. |
| `ElectricEquipmentDefinition#setDesignLevel` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates the design level to the EPModel ElectricEquipment object. |
| `ElectricEquipmentDefinition#setFractionLatent` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates to the EPModel ElectricEquipment object. |
| `ElectricEquipmentDefinition#setFractionLost` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates to the EPModel ElectricEquipment object. |
| `ElectricEquipmentDefinition#setFractionRadiant` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates to the EPModel ElectricEquipment object. |
| `ElectricEquipmentDefinition#setName` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates to the EPModel ElectricEquipment object. |
| `ElectricEquipmentDefinition.new(model)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Creates the underlying EPModel ElectricEquipment object. |
| `ElectricLoadCenterDistribution#addGenerator(generator)` |  |  | `resources/generator.rb`, `resources/pv.rb`, `resources/epmodel.rb` | Shim attaches microturbines and PVWatts generators through an `ElectricLoadCenter:Generators` list and sets `Baseload` if no operation scheme was specified. |
| `ElectricLoadCenterDistribution#electricalStorage` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Shim resolves the electrical storage pointer for meter creation. |
| `ElectricLoadCenterDistribution#generators` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Shim reads generator pointers from the load center's generator list. |
| `ElectricLoadCenterDistribution#inverter` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Shim resolves the inverter pointer for meter creation. |
| `ElectricLoadCenterDistribution#setElectricalStorage(storage)` |  |  | `resources/battery.rb`, `resources/epmodel.rb` | Shim writes the `Electrical Storage Object Name` pointer without changing the configured bus type or operating scheme. |
| `ElectricLoadCenterDistribution#setInverter(inverter)` |  |  | `resources/pv.rb`, `resources/epmodel.rb` | Shim writes the inverter pointer and sets `DirectCurrentWithInverter` if no bus type was specified. |
| `ElectricLoadCenterDistribution#setStorageChargePowerFractionSchedule` |  |  | `resources/battery.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the field pointers and supply legacy `Fractional` type limits for the power fraction schedules when they have none. |
| `ElectricLoadCenterDistribution#setStorageConverter` |  |  | `resources/battery.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the field pointers and supply legacy `Fractional` type limits for the power fraction schedules when they have none. |
| `ElectricLoadCenterDistribution#setStorageDischargePowerFractionSchedule` |  |  | `resources/battery.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the field pointers and supply legacy `Fractional` type limits for the power fraction schedules when they have none. |
| `ElectricLoadCenterDistribution#storageChargePowerFractionSchedule` |  |  | `resources/vehicle.rb`, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the field targets. |
| `ElectricLoadCenterDistribution#storageConverter` |  |  | `resources/vehicle.rb`, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the field targets. |
| `ElectricLoadCenterDistribution#storageDischargePowerFractionSchedule` |  |  | `resources/vehicle.rb`, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the field targets. |
| `ElectricLoadCenterStorageLiIonNMCBattery#setThermalZone` |  |  | `resources/battery.rb`, `tests/test_battery.rb`, `resources/epmodel.rb` | Missing EPModel accessors; shims use the `Zone Name` field. |
| `ElectricLoadCenterStorageLiIonNMCBattery#thermalZone` |  |  | `resources/battery.rb`, `tests/test_battery.rb`, `resources/epmodel.rb` | Missing EPModel accessors; shims use the `Zone Name` field. |
| `EnergyManagementSystemActuator#name` | Yes | Yes | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/waterheater.rb` |  |
| `EnergyManagementSystemActuator#setName` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemActuator.new(model_object, component_type, control_type)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel path uses the constructor without a SpaceLoadInstance cast; OpenStudio 3.12 retains its SpaceLoadInstance branch. EPModel stores the actuated component name as text, so the constructor shim adds [rename tracking](#recurring-terms). |
| `EnergyManagementSystemGlobalVariable#<=>` | Yes | Yes | `ReportSimulationOutput/measure.rb` |  |
| `EnergyManagementSystemGlobalVariable#handle` | Yes | Yes | `resources/airflow.rb` |  |
| `EnergyManagementSystemGlobalVariable#name` |  |  | `resources/airflow.rb`, `resources/epmodel.rb` | Shim returns the ERL variable name from the first extensible group; EPModel's inherited ModelObject name is empty. |
| `EnergyManagementSystemGlobalVariable#setName` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Shim writes the ERL variable name to the first extensible group; EPModel's inherited `setName` has no Name field to set. |
| `EnergyManagementSystemGlobalVariable.new` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemOutputVariable#emsVariableObject` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). EPModel references EMS variables by name only, so the shim returns an empty optional. |
| `EnergyManagementSystemOutputVariable#name` | Yes | Yes | `ReportSimulationOutput/measure.rb` |  |
| `EnergyManagementSystemOutputVariable#setEMSProgramOrSubroutineName(program)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim writes the program name to `EMS Program or Subroutine Name`, which is plain alpha (not an object reference) in the EnergyPlus IDD, so a pointer can't be set. Without it, EnergyPlus looks up the EMS variable only among global variables and fails for program-local variables (e.g., the `ReportSimulationOutput` load and unmet hours output variables, which are added after the measure's export normalization). The shim adds [rename tracking](#recurring-terms) for the program name (whole SFA/MF building runs). |
| `EnergyManagementSystemOutputVariable#setName` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemOutputVariable#setTypeOfDataInVariable` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemOutputVariable#setUnits` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemOutputVariable#setUpdateFrequency` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemOutputVariable.new` | Yes |  | `resources/model.rb` | Native constructor; [Direct IDF Export Normalization](#direct-idf-export-normalization) declares any EMS variable it references that is not a global variable or actuator (see also `EnergyManagementSystemOutputVariable#setEMSProgramOrSubroutineName` for program-local variables). |
| `EnergyManagementSystemProgram#addLine(line)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim appends a `ProgramLine` group, removes CR/LF and commas from program text, and stores `!` comments as field comments. |
| `EnergyManagementSystemProgram#lines` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Shim returns newline-terminated program lines, including any `!` field comment, like OpenStudio 3.x. |
| `EnergyManagementSystemProgram#name` | Yes | Yes | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/output.rb`, `resources/waterheater.rb` |  |
| `EnergyManagementSystemProgram#setLines(lines)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Shim clears the program lines and re-adds them through the `addLine` shim. |
| `EnergyManagementSystemProgram#setName` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemProgram.new` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemProgramCallingManager#addProgram` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemProgramCallingManager#setCallingPoint` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemProgramCallingManager#setName` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemProgramCallingManager.new` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemSensor#keyName` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). EPModel returns an `OptionalString`; shim returns a String like OpenStudio 3.x. |
| `EnergyManagementSystemSensor#name` | Yes | Yes | `resources/airflow.rb`, `resources/hotwater_appliances.rb`, `resources/hvac.rb`, `resources/output.rb`, `resources/waterheater.rb` |  |
| `EnergyManagementSystemSensor#setKeyName` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemSensor#setName` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemSensor#setOutputVariableOrMeterName` | Yes | Yes | `resources/model.rb` | Used after construction as an overload workaround. |
| `EnergyManagementSystemSensor.new(model)` | Yes | Yes | `resources/model.rb` | Uses model-only constructor, then sets the output name because the two-argument overload is unavailable. |
| `EnergyManagementSystemSensor.new(model, output_var_or_meter_name)` |  |  | `resources/model.rb` | Missing EPModel overload; called only by the OpenStudio 3.12 branch. The EPModel branch uses the model-only constructor and `setOutputVariableOrMeterName`. |
| `EnergyManagementSystemSubroutine#addLine(line)` |  |  | `resources/airflow.rb`, `resources/epmodel.rb` | Shim appends a `ProgramLine` group, removes CR/LF and commas from program text, and stores `!` comments as field comments. |
| `EnergyManagementSystemSubroutine#lines` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shares the `EnergyManagementSystemProgram` line shims. |
| `EnergyManagementSystemSubroutine#name` | Yes | Yes | `resources/airflow.rb` |  |
| `EnergyManagementSystemSubroutine#setLines(lines)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shares the `EnergyManagementSystemProgram` line shims. |
| `EnergyManagementSystemSubroutine#setName` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemSubroutine.new` | Yes | Yes | `resources/model.rb` |  |
| `EnergyManagementSystemTrendVariable.new(model, ems_object)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Native constructor takes the EMS variable name as text; shim passes the object's name (a global variable's ERL variable name) and adds [rename tracking](#recurring-terms). |
| `EvaporativeCoolerDirectResearchSpecial.new(model, availability_schedule)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native constructor takes only the model; shim sets the availability schedule. |
| `FanSystemModel#addSpeed` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Native call writes speed groups but leaves `Number of Speeds` blank. The shim writes the actual count for both EMS sensor setup and direct IDF export. |
| `FanSystemModel#designMaximumAirFlowRate` | Yes | Yes | `resources/airflow.rb` |  |
| `FanSystemModel#name` | Yes | Yes | `resources/airflow.rb`, `resources/hvac.rb` |  |
| `FanSystemModel#numberofSpeeds` | Yes |  | `resources/airflow.rb`, `resources/hvac.rb`, `resources/epmodel.rb` | Shim returns the legacy default of one when no count is set and reads the explicit count populated by the `addSpeed` shim. |
| `FanSystemModel#outletModelObject` | Yes | Yes | `resources/hvac.rb` | EPModel latent-degradation EMS sensors use the actual fan outlet node name; OpenStudio 3.12 retains its translator-generated node name. |
| `FanSystemModel#setAvailabilitySchedule` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel#setDesignMaximumAirFlowRate` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel#setDesignPowerSizingMethod` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel#setElectricPowerFunctionofFlowFractionCurve` | Yes | Yes | `resources/hvac.rb` |  |
| `FanSystemModel#setElectricPowerPerUnitFlowRate` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel#setEndUseSubcategory` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel#setMotorEfficiency` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel#setMotorInAirStreamFraction` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel#setName` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel#setSpeedControlMethod` | Yes | Yes | `resources/model.rb` |  |
| `FanSystemModel.new(model)` | Yes |  | `resources/hvac.rb`, `resources/model.rb`, `resources/epmodel.rb` | EPModel constructors create an unnamed `Schedule:Constant` as the availability schedule, orphaned once a real schedule is set (some other setters, e.g. the water heater ones, do clean up their replaced defaults). Constructor shim defaults to `alwaysOnDiscreteSchedule` as 3.12 does and removes the placeholder, so in-model `ScheduleConstant` counts match 3.12 (`tests/test_schedules.rb`). |
| `ForwardTranslator#setExcludeLCCObjects` |  |  | `resources/meta_measure.rb` | OpenStudio 3.12 only (see `ForwardTranslator#translateModel`). |
| `ForwardTranslator#translateModel(model)` |  |  | `resources/meta_measure.rb` | OpenStudio 3.12 only; the legacy ForwardTranslator accepts only OpenStudio Model. The EPModel branch exports with `Model#toIdfFile` and applies [Direct IDF Export Normalization](#direct-idf-export-normalization). |
| `FoundationKiva#addCustomBlock(material, depth, x, z)` |  |  | `resources/constructions.rb` | Implemented with extensible-group field writes in `epmodel.rb`. |
| `FoundationKiva#customBlocks` |  |  | `resources/constructions.rb`, tests, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the material fields and read the custom block extensible groups into simple block objects. |
| `FoundationKiva#exteriorHorizontalInsulationMaterial` |  |  | `resources/constructions.rb`, tests, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the material fields and read the custom block extensible groups into simple block objects. |
| `FoundationKiva#exteriorVerticalInsulationMaterial` |  |  | `resources/constructions.rb`, tests, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the material fields and read the custom block extensible groups into simple block objects. |
| `FoundationKiva#interiorHorizontalInsulationMaterial` |  |  | `resources/constructions.rb`, tests, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the material fields and read the custom block extensible groups into simple block objects. |
| `FoundationKiva#interiorVerticalInsulationMaterial` |  |  | `resources/constructions.rb`, tests, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the material fields and read the custom block extensible groups into simple block objects. |
| `FoundationKiva#numberofCustomBlocks` |  |  | `resources/constructions.rb`, tests, `resources/epmodel.rb` | Missing EPModel getters; shims resolve the material fields and read the custom block extensible groups into simple block objects. |
| `FoundationKiva#numExtensibleGroups` | Yes | Yes | `resources/epmodel.rb` | Used to enforce the ten-group limit. |
| `FoundationKiva#pushExtensibleGroup` | Yes | Yes | `resources/epmodel.rb` | Used by the `addCustomBlock` shim. |
| `FoundationKiva#setExteriorHorizontalInsulationMaterial(material)` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | EPModel lacks the typed material setter; a class-level override writes the material pointer to the corresponding `Foundation:Kiva` field. |
| `FoundationKiva#setExteriorVerticalInsulationMaterial(material)` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | EPModel lacks the typed material setter; a class-level override writes the material pointer to the corresponding `Foundation:Kiva` field. |
| `FoundationKiva#setInitialIndoorAirTemperature` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKiva#setInteriorHorizontalInsulationMaterial(material)` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | EPModel lacks the typed material setter; a class-level override writes the material pointer to the corresponding `Foundation:Kiva` field. |
| `FoundationKiva#setInteriorVerticalInsulationMaterial(material)` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | EPModel lacks the typed material setter; a class-level override writes the material pointer to the corresponding `Foundation:Kiva` field. |
| `FoundationKiva#setWallDepthBelowSlab` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKiva#setWallHeightAboveGrade` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKiva.new(model)` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setDeepGroundBoundaryCondition` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setDeepGroundDepth` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setFarFieldWidth` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setGroundSolarAbsorptivity` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setGroundSurfaceRoughness` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setGroundThermalAbsorptivity` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setMaximumCellGrowthCoefficient` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setMinimumCellDimension` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setSimulationTimestep` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setSoilConductivity` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setSoilDensity` | Yes | Yes | `resources/constructions.rb` |  |
| `FoundationKivaSettings#setSoilSpecificHeat` | Yes | Yes | `resources/constructions.rb` |  |
| `GeneratorMicroTurbine#electricalEfficiencyFunctionofPartLoadRatioCurve` |  |  | `resources/generator.rb` | Only used to remove a legacy constructor default; EPModel creates no default curve. |
| `GeneratorMicroTurbine#electricalEfficiencyFunctionofTemperatureCurve` |  |  | `resources/generator.rb` | Only used to remove a legacy constructor default; EPModel creates no default curve. |
| `GeneratorMicroTurbine#electricalPowerFunctionofTemperatureandElevationCurve` |  |  | `resources/generator.rb` | Only used to remove a legacy constructor default; EPModel creates no default curve. |
| `GeneratorMicroTurbine#setElectricalEfficiencyFunctionofPartLoadRatioCurve(curve)` |  |  | `resources/generator.rb`, `resources/epmodel.rb` | Shim writes the typed curve reference through the IDD field. |
| `GeneratorMicroTurbine#setElectricalEfficiencyFunctionofTemperatureCurve(curve)` |  |  | `resources/generator.rb`, `resources/epmodel.rb` | Shim writes the typed curve reference through the IDD field. |
| `GeneratorMicroTurbine#setElectricalPowerFunctionofTemperatureandElevationCurve(curve)` |  |  | `resources/generator.rb`, `resources/epmodel.rb` | Shim writes the typed curve reference through the IDD field. |
| `GeneratorPVWatts.new(model, capacity)` |  |  | `resources/pv.rb`, `resources/epmodel.rb` | Shim calls the native model-only constructor and sets DC system capacity. |
| `GroundHeatExchangerVertical#addGFunction(lnValue, gValue)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#boreHoleLength` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#boreHoleRadius` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#designFlowRate` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#gFunctionReferenceRatio` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#gFunctions` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#groundTemperature` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to `undisturbedGroundTemperatureModel().averageSoilSurfaceTemperature`. No direct EnergyPlus field; temperature is managed by undisturbed ground model. |
| `GroundHeatExchangerVertical#groundThermalConductivity` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#groundThermalHeatCapacity` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#maximumLengthofSimulation` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim returns default OptionalInt(1). No direct EnergyPlus field; this is a known EPModel limitation. |
| `GroundHeatExchangerVertical#numberofBoreHoles` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#removeAllGFunctions` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setBoreHoleLength(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setBoreHoleRadius(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setDesignFlowRate(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setGFunctionReferenceRatio(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setGroundTemperature(temperature)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim delegates to `undisturbedGroundTemperatureModel().setAverageSoilSurfaceTemperature()`. No direct EnergyPlus field; temperature is managed by undisturbed ground model. |
| `GroundHeatExchangerVertical#setGroundThermalConductivity(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setGroundThermalHeatCapacity(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setGroutThermalConductivity(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setMaximumLengthofSimulation(value)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim silently succeeds (returns true). No direct EnergyPlus field; this is a known EPModel limitation. |
| `GroundHeatExchangerVertical#setNumberofBoreHoles(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setPipeOutDiameter(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setPipeThermalConductivity(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setPipeThickness(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#setUTubeDistance(value)` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical#undisturbedGroundTemperatureModel` | Yes | Yes | `resources/hvac.rb` |  |
| `GroundHeatExchangerVertical.new(model, ground_temperature_model)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Constructor shim fills the associated vertical properties object's grout and pipe thermal heat capacities using the legacy ForwardTranslator defaults of 3.90E+06 and 1.77E+06 J/m3-K. EPModel does not currently initialize these required EnergyPlus fields. |
| `HVACComponent#name` | Yes | Yes | `resources/airflow.rb` |  |
| `IdfObject#clone(keepHandle)` | Yes | Yes | `resources/epmodel.rb` | Clones a model object's backing IDF object before adding the copy to the model for the indirect-DHW loop rebuild. |
| `InsideSurfaceConvectionAlgorithm#setAlgorithm` | Yes | Yes | `resources/simcontrols.rb` |  |
| `InteriorPartitionSurface#setConstruction` | Yes | Yes | `resources/epmodel.rb` |  |
| `InteriorPartitionSurface#setName` | Yes | Yes | `resources/epmodel.rb` |  |
| `InteriorPartitionSurface#setPointer` | Yes | Yes | `resources/epmodel.rb` | Sets the Space reference. |
| `InteriorPartitionSurface#setSurfaceArea` | Yes | Yes | `resources/epmodel.rb` |  |
| `InteriorPartitionSurface.new(vertices, model)` | Yes | Yes | `resources/epmodel.rb` | Underlying object for the InternalMass compatibility façade. |
| `InternalMass#internalMassDefinition` |  |  | `resources/constructions.rb` | Returns the façade used for construction assignment. |
| `InternalMass#setName` |  |  | `resources/model.rb` | Compatibility façade. |
| `InternalMass#setSpace` |  |  | `resources/model.rb` | Compatibility façade. |
| `InternalMass.new(definition)` |  |  | `resources/model.rb` | Compatibility façade over `InteriorPartitionSurface`. |
| `InternalMassDefinition#adjacentSurface` |  |  | `resources/constructions.rb` | Returns an empty optional; EPModel internal masses have no adjacent surface. |
| `InternalMassDefinition#setConstruction` |  |  | `resources/constructions.rb` | Delegates to `InteriorPartitionSurface#setConstruction`. |
| `InternalMassDefinition#setName` |  |  | `resources/model.rb` | Delegates to `InteriorPartitionSurface#setName`. |
| `InternalMassDefinition#setSpace` |  |  | `resources/model.rb` | Writes the EnergyPlus Space reference. |
| `InternalMassDefinition#setSurfaceArea` |  |  | `resources/model.rb` | Delegates to `InteriorPartitionSurface#setSurfaceArea`. |
| `InternalMassDefinition.new(model)` |  |  | `resources/model.rb` | Creates an `InteriorPartitionSurface` with placeholder vertices, then sets its explicit area. |
| `Lights#definition` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel objects carry the definition fields, so shims return the object itself; `to_OtherEquipmentDefinition` / `to_ElectricEquipmentDefinition` return it wrapped in an optional-like object (the inherited SWIG casts call module functions EPModel lacks). |
| `Lights#endUseSubcategory` | Yes | Yes | `resources/output.rb` |  |
| `Lights#lightsDefinition` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel objects carry the definition fields, so shims return the object itself; `to_OtherEquipmentDefinition` / `to_ElectricEquipmentDefinition` return it wrapped in an optional-like object (the inherited SWIG casts call module functions EPModel lacks). |
| `Lights#multiplier` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EnergyPlus space loads have no multiplier field and HPXML sets none, so shims return OpenStudio 3.12's default of 1. |
| `Lights#schedule` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the schedule fields. |
| `Lights#setEndUseSubcategory` | Yes | Yes | `resources/model.rb` |  |
| `Lights#setName` | Yes | Yes | `resources/model.rb` |  |
| `Lights#setSchedule(schedule)` |  |  | `resources/lighting.rb`, `resources/epmodel.rb` | Shim writes the `Schedule Name` object reference and supplies the legacy `Fractional` type limits when the schedule has none, as OpenStudio 3.12's schedule type registry does (needed for detailed `ScheduleFile` schedules created without limits). |
| `Lights#setSpace` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims write the `Zone or ZoneList or Space or SpaceList Name` and `Schedule Name` object references. |
| `Lights#space` |  |  | `resources/epmodel.rb`, `resources/output.rb` | Used by `--add-component-loads`. Shares the space-load `space` shim that resolves `Zone or ZoneList or Space or SpaceList Name`. |
| `Lights.new(definition)` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims return the underlying EPModel object held by the definition façade. |
| `LightsDefinition#setFractionRadiant` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel Lights object and delegates to it. |
| `LightsDefinition#setFractionVisible` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel Lights object and delegates to it. |
| `LightsDefinition#setLightingLevel` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel Lights object and delegates to it. |
| `LightsDefinition#setName` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel Lights object and delegates to it. |
| `LightsDefinition#setReturnAirFraction` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel Lights object and delegates to it. |
| `LightsDefinition.new(model)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel Lights object and delegates to it. |
| `MasslessOpaqueMaterial#setName` | Yes | Yes | `resources/model.rb` |  |
| `MasslessOpaqueMaterial.new` | Yes | Yes | `resources/model.rb` |  |
| `Material#name` | Yes | Yes | `resources/airflow.rb` |  |
| `MeterCustom#addKeyVarGroup(key, output_variable_or_meter)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim appends a group with `Key Name` and `Output Variable or Meter Name` fields. |
| `MeterCustom#keyVarGroups` |  |  | `resources/output.rb`, `resources/model.rb`, `resources/epmodel.rb` | Used by multi-unit custom meters. Shim returns `[key, variable]` pairs from the extensible groups, matching OpenStudio 3.x. |
| `MeterCustom#removeAllKeyVarGroups` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Shim clears the extensible groups; shared with `MeterCustomDecrement`. |
| `MeterCustom#setFuelType` | Yes | Yes | `resources/model.rb` |  |
| `MeterCustom#setName` | Yes | Yes | `resources/model.rb` |  |
| `MeterCustom.new` | Yes | Yes | `resources/model.rb` |  |
| `MeterCustomDecrement#addKeyVarGroup(key, output_variable_or_meter)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shares the extensible-group shim used by `MeterCustom`. |
| `MeterCustomDecrement#keyVarGroups` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shares the `MeterCustom#keyVarGroups` shim. |
| `Model#addObject(idf_object)` | Yes | Yes | `resources/epmodel.rb` | Adds the cloned boiler and pump IDF objects used by the indirect-DHW loop rebuild. |
| `Model#addObjects(objects, check_names)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Before copying, the shim re-derives provisional `Roof`/`Ceiling` surface types from the boundary condition (as in the export normalization) and refreshes [rename-tracked](#recurring-terms) names. After copying, it carries process-local `additionalProperties` features and virtual space transformations to the new handles, and remaps space shading groups (window overhangs) to the copied spaces; otherwise the merged spaces' transformations skip their `Shading:Zone:Detailed` surfaces (unit-multiplier `-10x` overhangs shading the wrong unit). |
| `Model#alwaysOffDiscreteSchedule` |  |  | `resources/hvac.rb`, `resources/meta_measure.rb`, `resources/epmodel.rb` | Shim creates or reuses a zero-valued constant schedule with discrete type limits. Unreferenced ones are removed by `remove_unused_schedule_constants` (see [Direct IDF Export Normalization](#direct-idf-export-normalization)). |
| `Model#alwaysOnDiscreteSchedule` | Yes | Yes | `resources/airflow.rb`, `resources/hvac.rb`, `resources/model.rb`, `resources/waterheater.rb` |  |
| `Model#getAirLoopHVACs` | Yes | Yes | `resources/airflow.rb` |  |
| `Model#getBoilerHotWaters` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getBuilding` | Yes | Yes | `resources/output.rb`, `ReportSimulationOutput/measure.rb`, `ReportUtilityBills/measure.rb` |  |
| `Model#getCoilCoolingDXMultiSpeeds` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilCoolingDXSingleSpeeds` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilCoolingWaterToAirHeatPumpEquationFits` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilCoolingWaterToAirHeatPumpVariableSpeedEquationFits` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilHeatingDXMultiSpeeds` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilHeatingDXSingleSpeeds` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilHeatingElectricMultiStages` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilHeatingElectrics` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilHeatingGass` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getCoilWaterHeatingDesuperheaters` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getConstructions` | Yes | Yes | `resources/airflow.rb` |  |
| `Model#getConvergenceLimits` | Yes | Yes | `resources/simcontrols.rb` |  |
| `Model#getElectricEquipmentDefinitions` |  |  | `tests/test_airflow.rb`, `resources/epmodel.rb` | EPModel equipment objects carry the definition fields (as the definition façades do), so the shims return `getElectricEquipments` / `getOtherEquipments`. |
| `Model#getElectricLoadCenterDistributions` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getElectricLoadCenterStorageConverters` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getEnergyManagementSystemGlobalVariables` | Yes | Yes | `resources/airflow.rb`, `resources/output.rb` |  |
| `Model#getEnergyManagementSystemPrograms` | Yes | Yes | `ReportSimulationOutput/measure.rb` |  |
| `Model#getEnergyManagementSystemSensors` | Yes | Yes | `resources/airflow.rb`, `resources/hvac.rb`, `resources/output.rb` |  |
| `Model#getFoundationKivas` | Yes | Yes | `resources/epmodel.rb` | Resolves the typed target for `adjacentFoundation`. |
| `Model#getFoundationKivaSettings` | Yes | Yes | `resources/constructions.rb` |  |
| `Model#getGroundHeatExchangerVerticals` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getInsideSurfaceConvectionAlgorithm` | Yes | Yes | `resources/simcontrols.rb` |  |
| `Model#getInternalMassDefinitions` |  |  | `tests/test_enclosure.rb`, `resources/epmodel.rb` | Used by unit tests. Shim returns `getInteriorPartitionSurfaces`, like `Model#getInternalMasss`. |
| `Model#getInternalMasss` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shim returns `getInteriorPartitionSurfaces`, which EPModel exports as EnergyPlus `InternalMass` objects. |
| `Model#getMaterials` | Yes | Yes | `resources/airflow.rb` |  |
| `Model#getModelObjects` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Shim delegates to EPModel's `Model#objects`, which returns an Array. |
| `Model#getObjectsByType` | Yes | Yes | `resources/epmodel.rb` | Enumerates generic shading IDD objects for the shading-group shim. |
| `Model#getOtherEquipmentDefinitions` |  |  | `tests/test_airflow.rb`, `resources/epmodel.rb` | EPModel equipment objects carry the definition fields (as the definition façades do), so the shims return `getElectricEquipments` / `getOtherEquipments`. |
| `Model#getOtherEquipments` | Yes | Yes | `resources/hvac.rb` | Counts existing equipment for unique names. |
| `Model#getOutputControlFiles` | Yes | Yes | `resources/output.rb` |  |
| `Model#getOutputControlReportingTolerances` | Yes | Yes | `resources/output.rb` |  |
| `Model#getOutputJSON` | Yes | Yes | `resources/output.rb` |  |
| `Model#getOutputMeters` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| `Model#getOutputTableMonthlys` | Yes | Yes | `resources/model.rb` |  |
| `Model#getOutputVariables` | Yes | Yes | `resources/model.rb` |  |
| `Model#getOutsideSurfaceConvectionAlgorithm` | Yes | Yes | `resources/simcontrols.rb` |  |
| `Model#getPumpVariableSpeeds` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getRunPeriod` | Yes | Yes | `resources/location.rb`, `resources/schedules.rb`, `resources/simcontrols.rb` |  |
| `Model#getRunPeriodControlDaylightSavingTime` | Yes | Yes | `resources/location.rb` |  |
| `Model#getScheduleFixedIntervals` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel has no interval schedules (HPXML detailed schedules use ScheduleFile), so the shim returns an empty list. |
| `Model#getScheduleTypeLimitss` | Yes | Yes | `resources/model.rb` |  |
| `Model#getShadingSurfaceGroups` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the process-local groups (see `ShadingSurfaceGroup.new`) that own `Shading:Building:Detailed` or `Shading:Zone:Detailed` objects. |
| `Model#getShadowCalculation` | Yes | Yes | `resources/simcontrols.rb` |  |
| `Model#getSimpleGlazings` | Yes | Yes | `resources/model.rb` |  |
| `Model#getSimulationControl` | Yes | Yes | `resources/simcontrols.rb` |  |
| `Model#getSite` | Yes | Yes | `resources/location.rb` |  |
| `Model#getSiteGroundTemperatureShallow` | Yes | Yes | `resources/location.rb` |  |
| `Model#getSiteWaterMainsTemperature` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| `Model#getSolarCollectorFlatPlateWaters` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getSolarCollectorIntegralCollectorStorages` | Yes |  | `resources/waterheater.rb`, `resources/output.rb`, tests, `resources/epmodel.rb` | EPModel SDK bug: these native collection getters segfault as soon as the model contains one object of that class (confirmed per class in a standalone model). One shim rebuilds them from `getObjectsByType` plus the single-object getter. |
| `Model#getSpaces` | Yes | Yes | `resources/waterheater.rb` |  |
| `Model#getStandardOpaqueMaterials` | Yes | Yes | `resources/model.rb` |  |
| `Model#getSurfacePropertyExposedFoundationPerimeters` | Yes | Yes | `resources/epmodel.rb` | Checks for an existing property before creating one. |
| `Model#getSurfaces` | Yes | Yes | `resources/geometry.rb` |  |
| `Model#getThermalZones` | Yes | Yes | `resources/output.rb`, `ReportSimulationOutput/measure.rb` |  |
| `Model#getTimestep` | Yes | Yes | `resources/simcontrols.rb` |  |
| `Model#getWeatherFile` |  |  | `resources/meta_measure.rb` | Missing EPModel method; called only by the OpenStudio 3.12 branch to find the EPW path. The EPModel branch uses `runner.lastEpwFilePath` (see `OSRunner#setLastEpwFilePath`). |
| `Model#getYearDescription` |  |  | `resources/location.rb`, `resources/schedules.rb`, tests, `resources/epmodel.rb` | EPModel has no YearDescription; shim returns a façade over the RunPeriod `Begin Year` (`yearDescription` wraps it in an optional-like object), so `schedules.rb` uses `model.getYearDescription.assumedYear` for both builds. `Location.apply_year` keeps its `Version::UseEPModel` branch because EPModel also writes the RunPeriod End Year and start day of week. |
| `Model#getZoneCapacitanceMultiplierResearchSpecial` | Yes | Yes | `resources/simcontrols.rb` |  |
| `Model#getZoneHVACDehumidifierDXs` | Yes | Yes | `resources/output.rb` |  |
| `Model#getZoneHVACFourPipeFanCoils` | Yes | Yes | `resources/airflow.rb` |  |
| `Model#objects` | Yes |  | `resources/model.rb`, `resources/meta_measure.rb`, `resources/epmodel.rb` | Native method returns untyped `WorkspaceObject`s; shim substitutes typed `EnergyManagementSystemGlobalVariable` objects so their `name`/`setName` shims apply when `prefix_object_names` renames objects. |
| `Model#setStrictnessLevel` | Yes | Yes | `measure.rb` |  |
| `Model#to_s` | Yes |  | `resources/output.rb` | Called only by the OpenStudio 3.12 branch to write the debug `in.osm`; under EPModel it returns EnergyPlus IDF text, so the file is not written (see [Debug Output](#debug-output)). |
| `Model#toIdfFile` | Yes |  | `resources/epmodel.rb`, `resources/meta_measure.rb` | Used for direct EPModel export because the legacy ForwardTranslator accepts only OpenStudio Model. See [Direct IDF Export Normalization](#direct-idf-export-normalization). Shim first applies the virtual space transformations to the vertices, as the legacy ForwardTranslator does. |
| `Model#workflowJSON` | Yes | Yes | `resources/model.rb` | `add_schedule_file` registers schedule-file directories with `filePaths`/`addFilePath`; the `ScheduleFile.new` shim resolves file names against them. |
| `Model#yearDescription` |  |  | `resources/location.rb`, `resources/schedules.rb`, tests, `resources/epmodel.rb` | EPModel has no YearDescription; shim returns a façade over the RunPeriod `Begin Year` (`yearDescription` wraps it in an optional-like object), so `schedules.rb` uses `model.getYearDescription.assumedYear` for both builds. `Location.apply_year` keeps its `Version::UseEPModel` branch because EPModel also writes the RunPeriod End Year and start day of week. |
| `Model.intersectSurfaces(spaces)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Shim converts each space's vertices to building coordinates, calls the native function, then converts them back. |
| `Model.matchSurfaces(spaces)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Shim converts each space's vertices to building coordinates, calls the native function, then converts them back. |
| `Model.new` | Yes | Yes | `resources/meta_measure.rb` |  |
| `ModelObject class .iddObjectType` | Yes | Yes | `resources/model.rb` | `merge_unit_models` finds unique objects by `OpenStudio::Model.const_get(osm_class).iddObjectType`, which returns `OS:` types in OpenStudio 3.x and EnergyPlus types in EPModel. |
| `ModelObject#additionalProperties` |  |  | `resources/epmodel.rb` | Returns the process-local compatibility adapter. |
| `ModelObject#clone(model)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Most EPModel classes inherit `IdfObject#clone`, which does not add the copy to the model (so casts like `clone.to_ScheduleConstant` fail). Shim adds the copy to the model and returns the typed object via `Model#get<Class>(handle)`, with its features. Classes with their own `clone` (e.g., `Loop`, the `Space` shim) are unaffected; `IdfObject#clone(keep_handle)` still uses the native method. |
| `ModelObject#clone` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Most EPModel classes inherit `IdfObject#clone`, which does not add the copy to the model (so casts like `clone.to_ScheduleConstant` fail). Shim adds the copy to the model and returns the typed object via `Model#get<Class>(handle)`, with its features. Classes with their own `clone` (e.g., `Loop`, the `Space` shim) are unaffected; `IdfObject#clone(keep_handle)` still uses the native method. |
| `ModelObject#directUseCount` |  |  | `resources/meta_measure.rb` | Missing EPModel method; called only by the OpenStudio 3.12 branch to remove unused always-on/off schedules from the translated workspace. The EPModel branch calls `remove_unused_schedule_constants` instead. |
| `ModelObject#getTarget` | Yes | Yes | `resources/epmodel.rb` | Resolves object references in association shims. |
| `ModelObject#iddObject` | Yes | Yes | `resources/epmodel.rb`, `resources/location.rb`, `resources/schedules.rb` | Used for generic RunPeriod field access and shim field lookup. |
| `ModelObject#name` | Yes | Yes | `resources/airflow.rb` |  |
| `ModelObject#setPointer` | Yes | Yes | `resources/epmodel.rb` | Used by relationship shims. |
| `ModelObject#to_AdditionalProperties` |  |  | `resources/output.rb`, `resources/meta_measure.rb`, `ReportSimulationOutput/measure.rb` | Cast is used only on the OpenStudio 3.12 path; EPModel uses a process-local `additionalProperties` adapter instead of model objects. |
| `ModelObject#to_AirLoopHVACUnitarySystem` | Yes | Yes | `resources/airflow.rb` |  |
| `ModelObject#to_BoilerHotWater` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilCoolingDXMultiSpeed` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilCoolingDXSingleSpeed` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilCoolingWaterToAirHeatPumpEquationFit` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilHeatingDXMultiSpeed` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilHeatingDXSingleSpeed` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilHeatingElectric` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilHeatingElectricMultiStage` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilHeatingGas` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilHeatingWaterToAirHeatPumpEquationFit` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilWaterHeatingAirToWaterHeatPumpWrapped` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_CoilWaterHeatingDesuperheater` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_ElectricEquipment` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_ElectricLoadCenterInverterPVWatts` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_ElectricLoadCenterStorageLiIonNMCBattery` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_EnergyManagementSystemOutputVariable` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_EvaporativeCoolerDirectResearchSpecial` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_FanSystemModel` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_GeneratorMicroTurbine` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_GeneratorPVWatts` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_Lights` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_Node` | Yes | Yes | `resources/airflow.rb` |  |
| `ModelObject#to_OtherEquipment` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_PumpConstantSpeed` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_ScheduleConstant` | Yes | Yes | `resources/schedules.rb` |  |
| `ModelObject#to_SpaceLoadInstance` |  |  | `resources/model.rb` | Used only by the OpenStudio 3.12 actuator path; EPModel exposes no SpaceLoadInstance type or cast. |
| `ModelObject#to_WaterHeaterMixed` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_WaterHeaterStratified` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_WaterUseConnections` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_WaterUseEquipment` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_ZoneHVACBaseboardConvectiveElectric` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_ZoneHVACBaseboardConvectiveWater` | Yes | Yes | `resources/output.rb` |  |
| `ModelObject#to_ZoneHVACDehumidifierDX` | Yes | Yes | `resources/output.rb` |  |
| `Node#airLoopHVAC` | Yes | Yes | `resources/airflow.rb` |  |
| `Node#name` | Yes | Yes | `resources/airflow.rb` |  |
| `Node#setpointManagers` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel returns a vector that is not iterable from Ruby; the EPModel resource branch finds scheduled setpoint managers by their target node. The helper is intentionally narrower than the general getter, so a class-level override would change its semantics. |
| `OptionalAirLoopHVAC#get` | Yes | Yes | `resources/airflow.rb` |  |
| `OptionalAirLoopHVACUnitarySystem#get` | Yes | Yes | `resources/airflow.rb` |  |
| `OptionalAirLoopHVACUnitarySystem#is_initialized` | Yes | Yes | `resources/airflow.rb` |  |
| `OptionalBoilerHotWater#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilCoolingDXMultiSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilCoolingDXSingleSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilCoolingWaterToAirHeatPumpEquationFit#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilHeatingDXMultiSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilHeatingDXSingleSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilHeatingElectric#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilHeatingElectricMultiStage#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilHeatingGas#get` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilHeatingGas#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilHeatingWaterToAirHeatPumpEquationFit#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilWaterHeatingAirToWaterHeatPumpWrapped#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalCoilWaterHeatingDesuperheater#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalElectricEquipment#get` | Yes | Yes | `resources/output.rb` |  |
| `OptionalElectricEquipment#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalElectricLoadCenterInverterPVWatts#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalElectricLoadCenterStorageLiIonNMCBattery#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalEnergyManagementSystemOutputVariable#get` | Yes | Yes | `resources/output.rb` |  |
| `OptionalEnergyManagementSystemOutputVariable#is_initialized` | Yes | Yes | `resources/output.rb`, `resources/waterheater.rb`, `ReportSimulationOutput/measure.rb` |  |
| `OptionalEvaporativeCoolerDirectResearchSpecial#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalFanSystemModel#get` | Yes | Yes | `resources/airflow.rb` |  |
| `OptionalFanSystemModel#is_initialized` | Yes | Yes | `resources/airflow.rb`, `resources/output.rb` |  |
| `OptionalFoundationKiva#get` | Yes | Yes | `resources/geometry.rb` |  |
| `OptionalGeneratorMicroTurbine#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalGeneratorPVWatts#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalHVACComponent#get` | Yes | Yes | `resources/airflow.rb` |  |
| `OptionalHVACComponent#is_initialized` | Yes | Yes | `resources/airflow.rb` |  |
| `OptionalLights#get` | Yes | Yes | `resources/output.rb` |  |
| `OptionalLights#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalModel#get` | Yes | Yes | `ReportSimulationOutput/measure.rb`, `ReportUtilityBills/measure.rb` |  |
| `OptionalNode#get` | Yes | Yes | `resources/airflow.rb` |  |
| `OptionalOtherEquipment#get` | Yes | Yes | `resources/output.rb` |  |
| `OptionalOtherEquipment#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalPumpConstantSpeed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalSchedule#get` | Yes | Yes | `resources/constructions.rb` |  |
| `OptionalSchedule#is_initialized` | Yes | Yes | `resources/waterheater.rb` |  |
| `OptionalScheduleConstant#is_initialized` | Yes | Yes | `resources/schedules.rb` |  |
| `OptionalScheduleRuleset#get` | Yes | Yes | `resources/constructions.rb` |  |
| `OptionalScheduleRuleset#is_initialized` | Yes | Yes | `resources/constructions.rb` |  |
| `OptionalSpace#get` | Yes | Yes | `resources/airflow.rb`, `resources/output.rb` |  |
| `OptionalSpace#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalSurface#get` | Yes | Yes | `resources/geometry.rb` |  |
| `OptionalSurface#is_initialized` | Yes | Yes | `resources/constructions.rb` |  |
| `OptionalSurface.new` | Yes | Yes | `resources/epmodel.rb` | Empty optional returned by the InternalMass compatibility façade. |
| `OptionalSurfacePropertyExposedFoundationPerimeter.new` | Yes | Yes | `resources/epmodel.rb` | Wraps the exposed-perimeter object returned by the Surface shim. |
| `OptionalThermalZone#get` | Yes | Yes | `resources/geometry.rb`, `resources/hvac.rb` |  |
| `OptionalThermostatSetpointDualSetpoint#get` | Yes | Yes | `resources/constructions.rb` |  |
| `OptionalThermostatSetpointDualSetpoint#is_initialized` | Yes | Yes | `resources/constructions.rb` |  |
| `OptionalWaterHeaterMixed#get` | Yes | Yes | `resources/output.rb` |  |
| `OptionalWaterHeaterMixed#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalWaterHeaterStratified#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalWaterUseConnections#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalWaterUseEquipment#get` | Yes | Yes | `resources/output.rb` |  |
| `OptionalWaterUseEquipment#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalZoneHVACBaseboardConvectiveElectric#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalZoneHVACBaseboardConvectiveWater#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OptionalZoneHVACDehumidifierDX#is_initialized` | Yes | Yes | `resources/output.rb` |  |
| `OSRunner#setLastEpwFilePath(path)` | Yes |  | `measure.rb`, `resources/epmodel.rb` | The OpenStudio 4.0 workflow resolves the weather file only at initialization (OSW `weather_file` or seed model) and runs EnergyPlus on `<run dir>/in.epw`; unlike 3.x, it ignores a weather file set by a model measure, so OSW runs failed with "no weather file found". When running under an OSW, the shim also copies the EPW to the workflow run directory as `in.epw`. Remaining work: the 4.0 workflow should pick up `runner.lastEpwFilePath` after model measures. |
| `OtherEquipment#definition` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel objects carry the definition fields, so shims return the object itself; `to_OtherEquipmentDefinition` / `to_ElectricEquipmentDefinition` return it wrapped in an optional-like object (the inherited SWIG casts call module functions EPModel lacks). |
| `OtherEquipment#endUseSubcategory` | Yes | Yes | `resources/output.rb`, `resources/waterheater.rb` |  |
| `OtherEquipment#fuelType` | Yes | Yes | `resources/output.rb` |  |
| `OtherEquipment#multiplier` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EnergyPlus space loads have no multiplier field and HPXML sets none, so shims return OpenStudio 3.12's default of 1. |
| `OtherEquipment#name` | Yes | Yes | `resources/airflow.rb`, `resources/hvac.rb` |  |
| `OtherEquipment#otherEquipmentDefinition` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel objects carry the definition fields, so shims return the object itself; `to_OtherEquipmentDefinition` / `to_ElectricEquipmentDefinition` return it wrapped in an optional-like object (the inherited SWIG casts call module functions EPModel lacks). |
| `OtherEquipment#schedule` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the schedule fields. |
| `OtherEquipment#setEndUseSubcategory` | Yes | Yes | `resources/model.rb` |  |
| `OtherEquipment#setFuelType` | Yes | Yes | `resources/model.rb` |  |
| `OtherEquipment#setName` | Yes | Yes | `resources/model.rb` |  |
| `OtherEquipment#setSchedule(schedule)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim writes the `Schedule Name` object reference. |
| `OtherEquipment#setSpace(space)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim writes the `Zone or ZoneList or Space or SpaceList Name` object reference. |
| `OtherEquipment#space` |  |  | `resources/epmodel.rb`, `resources/output.rb` | Used by `--add-component-loads`. Shares the space-load `space` shim that resolves `Zone or ZoneList or Space or SpaceList Name`. |
| `OtherEquipment.new(definition)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim returns the underlying EPModel OtherEquipment object held by the definition façade. |
| `OtherEquipmentDefinition#setDesignLevel` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates the design level to the EPModel OtherEquipment object. |
| `OtherEquipmentDefinition#setFractionLatent` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates to the EPModel OtherEquipment object. |
| `OtherEquipmentDefinition#setFractionLost` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates to the EPModel OtherEquipment object. |
| `OtherEquipmentDefinition#setFractionRadiant` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates to the EPModel OtherEquipment object. |
| `OtherEquipmentDefinition#setName` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade delegates to the EPModel OtherEquipment object. |
| `OtherEquipmentDefinition.new(model)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Creates the underlying EPModel OtherEquipment object. |
| `OutputControlFiles#setOutputAUDIT` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputBND` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputCSV` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputEIO` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputESO` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputMDD` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputMTD` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputMTR` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputPerfLog` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputRDD` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputSHD` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlFiles#setOutputSQLite` | Yes |  | `resources/output.rb` | Native setter, but EnergyPlus writes an empty `eplusout.sql` unless [Direct IDF Export Normalization](#direct-idf-export-normalization) adds the `Output:SQLite` object the legacy ForwardTranslator adds. |
| `OutputControlFiles#setOutputTabular` | Yes |  | `resources/output.rb` | Native setter; [Direct IDF Export Normalization](#direct-idf-export-normalization) adds the legacy ForwardTranslator's `AllSummary` reports and HTML table style when missing. |
| `OutputControlReportingTolerances#setToleranceforTimeCoolingSetpointNotMet` | Yes | Yes | `resources/output.rb` |  |
| `OutputControlReportingTolerances#setToleranceforTimeHeatingSetpointNotMet` | Yes | Yes | `resources/output.rb` |  |
| `OutputDiagnostics#addKey(key)` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. EPModel exposes no OutputDiagnostics methods; shim appends a `Key` extensible group, skipping duplicates like OpenStudio 3.x. |
| `OutputJSON#setOptionType` | Yes | Yes | `resources/output.rb` |  |
| `OutputJSON#setOutputJSON` | Yes | Yes | `resources/output.rb` |  |
| `OutputJSON#setOutputMessagePack` | Yes | Yes | `resources/output.rb` |  |
| `OutputMeter#name` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| `OutputMeter#reportingFrequency` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| `OutputMeter#setName` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| `OutputMeter#setReportingFrequency` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| `OutputMeter.new(model)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel has no OutputMeter class; a façade over `Output:Meter` reads and writes `Key Name` and `Reporting Frequency`. |
| `OutputTableMonthly#addMonthlyVariableGroup` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| `OutputTableMonthly#digitsAfterDecimal` | Yes | Yes | `resources/model.rb` |  |
| `OutputTableMonthly#getMonthlyVariableGroup` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| `OutputTableMonthly#name` | Yes | Yes | `resources/model.rb` |  |
| `OutputTableMonthly#numberofMonthlyVariableGroups` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Missing EPModel methods; shims append and read the variable/aggregation extensible groups. |
| `OutputTableMonthly#setDigitsAfterDecimal` | Yes | Yes | `resources/model.rb` |  |
| `OutputTableMonthly#setName` | Yes | Yes | `resources/model.rb` |  |
| `OutputTableMonthly.new` | Yes | Yes | `resources/model.rb` |  |
| `OutputVariable#keyValue` | Yes | Yes | `resources/model.rb` |  |
| `OutputVariable#setKeyValue` | Yes | Yes | `resources/model.rb` |  |
| `OutputVariable#setReportingFrequency` | Yes | Yes | `resources/model.rb` |  |
| `OutputVariable#variableName` | Yes | Yes | `resources/model.rb` |  |
| `OutputVariable.new` | Yes | Yes | `resources/model.rb` |  |
| `OutsideSurfaceConvectionAlgorithm#setAlgorithm` | Yes | Yes | `resources/simcontrols.rb` |  |
| `People#activityLevelSchedule` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the schedule fields. |
| `People#definition` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel objects carry the definition fields, so shims return the object itself; `to_OtherEquipmentDefinition` / `to_ElectricEquipmentDefinition` return it wrapped in an optional-like object (the inherited SWIG casts call module functions EPModel lacks). |
| `People#multiplier` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EnergyPlus space loads have no multiplier field and HPXML sets none, so shims return OpenStudio 3.12's default of 1. |
| `People#numberOfPeople` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims read the fields as optional doubles. |
| `People#numberofPeopleSchedule` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the schedule fields. |
| `People#peopleDefinition` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel objects carry the definition fields, so shims return the object itself; `to_OtherEquipmentDefinition` / `to_ElectricEquipmentDefinition` return it wrapped in an optional-like object (the inherited SWIG casts call module functions EPModel lacks). |
| `People#sensibleHeatFraction` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims read the fields as optional doubles. |
| `People#setActivityLevelSchedule(schedule)` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Shim writes the activity schedule pointer and supplies the legacy `ActivityLevel` type limits when the schedule has none. |
| `People#setName` | Yes | Yes | `resources/internal_gains.rb` |  |
| `People#setNumberofPeopleSchedule(schedule)` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Shim writes the number-of-people schedule pointer and supplies the legacy `Fractional` type limits when the schedule has none (needed for detailed `ScheduleFile` schedules created without limits). |
| `People#setSpace` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims write the `Zone or ZoneList or Space or SpaceList Name` and `Schedule Name` object references. |
| `People#space` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shares the space-load `space` shim that resolves `Zone or ZoneList or Space or SpaceList Name`. |
| `People.new(definition)` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims return the underlying EPModel object held by the definition façade. |
| `PeopleDefinition#setCarbonDioxideGenerationRate` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel People object and writes the fields onto it. |
| `PeopleDefinition#setEnableASHRAE55ComfortWarnings` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel People object and writes the fields onto it. |
| `PeopleDefinition#setFractionRadiant` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel People object and writes the fields onto it. |
| `PeopleDefinition#setMeanRadiantTemperatureCalculationType(value)` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Part of the `PeopleDefinition` façade, which writes fields onto the EPModel `People` object. Maps the legacy OpenStudio `ZoneAveraged` value to EnergyPlus `EnclosureAveraged`, which the EnergyPlus IDD (and `Model#addObjects`) require. |
| `PeopleDefinition#setName` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel People object and writes the fields onto it. |
| `PeopleDefinition#setNumberofPeople` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel People object and writes the fields onto it. |
| `PeopleDefinition#setSensibleHeatFraction` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel People object and writes the fields onto it. |
| `PeopleDefinition.new(model)` |  |  | `resources/internal_gains.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel People object and writes the fields onto it. |
| `PipeAdiabatic#addToNode` | Yes | Yes | `resources/waterheater.rb` |  |
| `PipeAdiabatic.new` | Yes | Yes | `resources/model.rb` |  |
| `PlantLoop#addAvailabilityManager(availability_manager)` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel SDK gap: only `AvailabilityManagerNightCycle` derives from `AvailabilityManager`, so the native method rejects other types (e.g., `AvailabilityManagerDifferentialThermostat`). Shim appends them to the loop's `AvailabilityManagerAssignmentList` by object type and name. |
| `PlantLoop#addDemandBranchForComponent` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | For water baseboards, the OpenStudio 3.12 branch adds the coil to the loop before creating the baseboard; the EPModel branch (`add_baseboard_coil_to_plant_loop`) adds the baseboard's transient child coil after attaching the baseboard to the zone (see `ZoneHVACBaseboardConvectiveWater#heatingCoil`). |
| `PlantLoop#addSupplyBranchForComponent` | Yes | Yes | `resources/waterheater.rb` |  |
| `PlantLoop#clone(model)` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel's `Loop::clone` currently returns an empty Catchall object. The indirect-DHW path rebuilds a dedicated boiler loop in the EPModel compatibility layer by copying loop/sizing settings and recreating boiler-side components; general loop cloning remains an SDK gap. |
| `PlantLoop#fluidType` | Yes |  | tests, `resources/epmodel.rb` | After the `setGlycolFluidType` shim the native getter returns `UserDefinedFluidType`; shim reports the referenced `FluidProperties:GlycolConcentration` glycol type (e.g., `PropyleneGlycol`) as 3.12 does. |
| `PlantLoop#setFluidType` | Yes | Yes | `resources/model.rb` | Used for non-glycol loops by both builds; glycol loops use `PlantLoop#setGlycolFluidType` under EPModel. |
| `PlantLoop#setGlycolConcentration` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | EPModel's native implementation does not successfully preserve the legacy concentration on the EnergyPlus PlantLoop. The EPModel path instead uses `setGlycolFluidType` to create glycol property objects and set `UserDefinedFluidType`, preserving the requested concentration. |
| `PlantLoop#setGlycolFluidType(glycol_type, concentration)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Compatibility helper creates `FluidProperties:GlycolConcentration` and `FluidProperties:Name` and links the PlantLoop to them. The 3.12 path retains its native fluid type and concentration setters. |
| `PlantLoop#setLoadDistributionScheme(scheme)` | Yes | Yes | `resources/epmodel.rb` | Copies the source loop's setting when rebuilding the dedicated indirect-DHW loop. See [Direct IDF Export Normalization](#direct-idf-export-normalization) for space-heating boiler loops. |
| `PlantLoop#setMaximumLoopFlowRate` | Yes | Yes | `resources/model.rb` |  |
| `PlantLoop#setName` | Yes | Yes | `resources/model.rb` |  |
| `PlantLoop#setPlantLoopVolume` | Yes | Yes | `resources/model.rb` |  |
| `PlantLoop#sizingPlant` | Yes | Yes | `resources/waterheater.rb` |  |
| `PlantLoop#supplyInletNode` | Yes | Yes | `resources/waterheater.rb` |  |
| `PlantLoop#supplyOutletNode` | Yes | Yes | `resources/waterheater.rb` |  |
| `PlantLoop.new` | Yes |  | `resources/model.rb` | Native constructor; the exported loop relies on [Direct IDF Export Normalization](#direct-idf-export-normalization) for operation schemes, demand-side endpoint branches, and boiler load distribution. |
| `PumpVariableSpeed#addToNode` | Yes | Yes | `resources/waterheater.rb` |  |
| `PumpVariableSpeed#setCoefficient1ofthePartLoadPerformanceCurve` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setCoefficient2ofthePartLoadPerformanceCurve` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setCoefficient3ofthePartLoadPerformanceCurve` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setCoefficient4ofthePartLoadPerformanceCurve` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setFractionofMotorInefficienciestoFluidStream` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setMinimumFlowRate` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setMotorEfficiency` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setName` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setPumpControlType` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setRatedFlowRate` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setRatedPowerConsumption` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed#setRatedPumpHead` | Yes | Yes | `resources/model.rb` |  |
| `PumpVariableSpeed.new` | Yes | Yes | `resources/model.rb` |  |
| `RunPeriod#getInt` | Yes | Yes | `resources/schedules.rb` | Generic field-index read of Begin Year. Remaining work: EPModel has no typed accessors for RunPeriod `Begin Year`, `End Year`, and `Day of Week for Start Day`; replace the field-index access when they are exposed. |
| `RunPeriod#iddObject` | Yes | Yes | `resources/location.rb`, `resources/schedules.rb` | Retrieves field indices for generic RunPeriod field access. |
| `RunPeriod#setBeginDayOfMonth` | Yes | Yes | `resources/simcontrols.rb` |  |
| `RunPeriod#setBeginMonth` | Yes | Yes | `resources/simcontrols.rb` |  |
| `RunPeriod#setEndDayOfMonth` | Yes | Yes | `resources/simcontrols.rb` |  |
| `RunPeriod#setEndMonth` | Yes | Yes | `resources/simcontrols.rb` |  |
| `RunPeriod#setInt` | Yes | Yes | `resources/location.rb` | Generic field-index writes for Begin/End Year. Remaining work: EPModel has no typed accessors for RunPeriod `Begin Year`, `End Year`, and `Day of Week for Start Day`; replace the field-index access when they are exposed. |
| `RunPeriod#setString` | Yes | Yes | `resources/location.rb` | Generic field-index write for Day of Week for Start Day. Remaining work: EPModel has no typed accessors for RunPeriod `Begin Year`, `End Year`, and `Day of Week for Start Day`; replace the field-index access when they are exposed. |
| `RunPeriodControlDaylightSavingTime#endDate` | Yes |  | tests, `resources/epmodel.rb` | EPModel returns the raw field string (e.g., `Mar 12`); shim parses it into an `OpenStudio::Date` in `getYearDescription.assumedYear` as 3.12 does. Tests look the object up via `OpenStudio::Model::RunPeriodControlDaylightSavingTime.iddObjectType` rather than the `OS:` IDD name. |
| `RunPeriodControlDaylightSavingTime#setEndDate` | Yes | Yes | `resources/location.rb` |  |
| `RunPeriodControlDaylightSavingTime#setStartDate` | Yes | Yes | `resources/location.rb` |  |
| `RunPeriodControlDaylightSavingTime#startDate` | Yes |  | tests, `resources/epmodel.rb` | EPModel returns the raw field string (e.g., `Mar 12`); shim parses it into an `OpenStudio::Date` in `getYearDescription.assumedYear` as 3.12 does. Tests look the object up via `OpenStudio::Model::RunPeriodControlDaylightSavingTime.iddObjectType` rather than the `OS:` IDD name. |
| `Schedule#name` | Yes | Yes | `measure.rb` |  |
| `Schedule#remove` | Yes | Yes | `resources/waterheater.rb` |  |
| `Schedule#to_ScheduleRuleset` | Yes | Yes | `resources/constructions.rb` |  |
| `ScheduleConstant#name` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| `ScheduleConstant#setName` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleConstant#setScheduleTypeLimits` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleConstant#setValue` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleConstant.new(model)` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleDay#addValue` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleDay#setName` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleDay#times` | Yes | Yes | `resources/schedules.rb` |  |
| `ScheduleDay#values` | Yes | Yes | `resources/constructions.rb` |  |
| `ScheduleFile#setTranslateFileWithRelativePath` | Yes |  | `resources/model.rb` | Deprecated no-op as of 4.0.0 (Schedule:File is no longer translated) that logs a deprecation message per schedule, so `add_schedule_file` calls it only when `Version::UseEPModel` is false. The `ScheduleFile.new` shim keeps the relative file name instead. |
| `ScheduleFile.new(model, file_path)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Native constructor raises unless it can find `file_path` directly. Constructor shim resolves a relative name through the native `Model#workflowJSON`'s `findFile`, matching OpenStudio 3.12, then restores the relative name with `setFileName` (which does not check existence) so the IDF references the CSV relative to the run directory, as the legacy ForwardTranslator does with `setTranslateFileWithRelativePath(true)`. |
| `ScheduleRule#daySchedule` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#endDate` | Yes |  | tests, `resources/epmodel.rb` | EPModel stores only month/day and returns dates in 2009; shim rebuilds them in `getYearDescription.assumedYear` as 3.12 does. |
| `ScheduleRule#setApplyFriday` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#setApplyMonday` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#setApplySaturday` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#setApplySunday` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#setApplyThursday` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#setApplyTuesday` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#setApplyWednesday` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#setEndDate` | Yes | Yes | `resources/model.rb`, `resources/schedules.rb` |  |
| `ScheduleRule#setName` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#setStartDate` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRule#startDate` | Yes |  | tests, `resources/epmodel.rb` | EPModel stores only month/day and returns dates in 2009; shim rebuilds them in `getYearDescription.assumedYear` as 3.12 does. |
| `ScheduleRule.new(schedule)` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Constructor shim assigns the ruleset's type limits to its day schedule when limits exist. |
| `ScheduleRuleset#defaultDaySchedule` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRuleset#getActiveRuleIndices` | Yes | Yes | `resources/schedules.rb` |  |
| `ScheduleRuleset#getDaySchedule(date)` | Yes | Yes | `resources/constructions.rb` | EPModel provides a single-date getter; OpenStudio 3.12 uses a date-range getter returning a collection. The resource branch keeps the API shapes explicit instead of adding a partial range-method override. |
| `ScheduleRuleset#getDaySchedules(start_date, end_date)` | Yes | Yes | `resources/constructions.rb` | Called only by the OpenStudio 3.12 branch; the EPModel branch uses `getDaySchedule(date)`. The native EPModel range getter returns the same day schedule (verified inside and outside a rule's date range), so the switch could be removed. |
| `ScheduleRuleset#name` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRuleset#scheduleRules` | Yes |  | tests, `resources/epmodel.rb` | EPModel returns a `ScheduleRuleVector`; shim returns an Array like OpenStudio 3.12 (callers subtract rule lists). |
| `ScheduleRuleset#setName` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleRuleset#setScheduleTypeLimits` | Yes |  | `resources/model.rb`, `resources/epmodel.rb` | Shim propagates type limits to the default, special, and rule day schedules; native EPModel only updates the ruleset. |
| `ScheduleRuleset.new(model)` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleTypeLimits#name` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleTypeLimits#setLowerLimitValue` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleTypeLimits#setName` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleTypeLimits#setNumericType` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleTypeLimits#setUpperLimitValue` | Yes | Yes | `resources/model.rb` |  |
| `ScheduleTypeLimits.new(model)` | Yes | Yes | `resources/model.rb` |  |
| `SetpointManagerFollowGroundTemperature#addToNode(node)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel's native method rejects the plant supply outlet node; the shim first tries the native method, then assigns that node directly for this specific case. |
| `SetpointManagerScheduled#addToNode` | Yes | Yes | `resources/waterheater.rb` |  |
| `SetpointManagerScheduled#setSchedule(schedule)` | Yes | Yes | `resources/epmodel.rb` | Constructor compatibility shim assigns the schedule after creating the model-only object. |
| `SetpointManagerScheduled.new(model, schedule)` |  |  | `resources/waterheater.rb`, `resources/hvac.rb`, `resources/epmodel.rb` | EPModel constructor shim creates the manager with `model`, then calls `setSchedule(schedule)`; OpenStudio 3.12 uses the native overload. |
| `ShadingSurface#additionalProperties` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim reads neighbor azimuth and distance from process-local metadata. |
| `ShadingSurface#setVertices(vertices)` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim rewrites vertex extensible groups after transformation. |
| `ShadingSurface#vertices` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim reads vertex extensible groups. |
| `ShadingSurface.new(vertices, model)` |  |  | `resources/geometry.rb`, `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel has no ShadingSurface/ShadingSurfaceGroup and EnergyPlus has no shading group object; shim creates a `Shading:Building:Detailed` object (as the legacy ForwardTranslator does for building shading groups) and returns a façade with `name`, `setName`, `setShadingSurfaceGroup`, `vertices`, `setVertices`, and `additionalProperties`. |
| `ShadingSurfaceGroup#name` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the process-local group name. |
| `ShadingSurfaceGroup#shadingSurfaces` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim returns the shading objects whose group id feature matches this group. |
| `ShadingSurfaceGroup#space` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Used by [unit merging](#recurring-terms). Returns the space recorded by the `SubSurface#addOverhang` shim (remapped to the copied space by the `Model#addObjects` shim), or an empty optional for building shading groups. |
| `ShadingSurfaceGroup.new(model)` |  |  | `resources/geometry.rb`, `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel has no ShadingSurface/ShadingSurfaceGroup and EnergyPlus has no shading group object; shim returns a process-local group (name and id); surfaces store the group id as a feature, which the `Model#addObjects` shim copies. |
| `ShadowCalculation#setMaximumFiguresInShadowOverlapCalculations` | Yes | Yes | `resources/simcontrols.rb` |  |
| `ShadowCalculation#setShadingCalculationUpdateFrequency` | Yes | Yes | `resources/simcontrols.rb` |  |
| `SimpleGlazing#name` | Yes | Yes | `resources/model.rb` |  |
| `SimpleGlazing#setName` | Yes | Yes | `resources/model.rb` |  |
| `SimpleGlazing#setSolarHeatGainCoefficient` | Yes | Yes | `resources/model.rb` |  |
| `SimpleGlazing#setUFactor` | Yes | Yes | `resources/model.rb` |  |
| `SimpleGlazing#solarHeatGainCoefficient` | Yes | Yes | `resources/model.rb` |  |
| `SimpleGlazing#uFactor` | Yes | Yes | `resources/model.rb` |  |
| `SimpleGlazing.new(model)` | Yes | Yes | `resources/model.rb` |  |
| `SimulationControl#setRunSimulationforSizingPeriods` | Yes | Yes | `resources/simcontrols.rb` |  |
| `Site#setElevation` | Yes | Yes | `resources/location.rb` |  |
| `Site#setKeepSiteLocationInformation` | Yes | Yes | `resources/location.rb` |  |
| `Site#setLatitude` | Yes | Yes | `resources/location.rb` |  |
| `Site#setLongitude` | Yes | Yes | `resources/location.rb` |  |
| `Site#setName` | Yes | Yes | `resources/location.rb` |  |
| `Site#setTerrain` | Yes | Yes | `resources/airflow.rb` |  |
| `Site#setTimeZone` | Yes | Yes | `resources/location.rb` |  |
| `SiteGroundTemperatureDeep#resetAllMonths` |  |  | `resources/location.rb`, `resources/epmodel.rb` | Shares the `SiteGroundTemperatureShallow` helpers. |
| `SiteGroundTemperatureDeep#setAllMonthlyTemperatures` |  |  | `resources/location.rb`, `resources/epmodel.rb` | Shares the `SiteGroundTemperatureShallow` helpers. |
| `SiteGroundTemperatureShallow#resetAllMonths` |  |  | `resources/location.rb` | Compatibility helper delegates to native monthly reset methods. |
| `SiteGroundTemperatureShallow#setAllMonthlyTemperatures` |  |  | `resources/location.rb` | Compatibility helper delegates to native monthly setters. |
| `SiteWaterMainsTemperature#setAnnualAverageOutdoorAirTemperature` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| `SiteWaterMainsTemperature#setCalculationMethod` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| `SiteWaterMainsTemperature#setMaximumDifferenceInMonthlyAverageOutdoorAirTemperatures` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| `SizingPlant#setDesignLoopExitTemperature` | Yes | Yes | `resources/waterheater.rb` |  |
| `SizingPlant#setLoopDesignTemperatureDifference` | Yes | Yes | `resources/waterheater.rb` |  |
| `SolarCollectorFlatPlateWater#setSurface` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the `Surface Name` pointer (the surface can be a `ShadingSurface` façade). |
| `SolarCollectorIntegralCollectorStorage#setSolarCollectorPerformance` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel ICS collectors neither create nor expose their `IntegralCollectorStorageParameters` object; the getter shim creates and links one when missing, and the setter writes the pointer. |
| `SolarCollectorIntegralCollectorStorage#setSurface` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Missing EPModel setters; shims write the `Surface Name` pointer (the surface can be a `ShadingSurface` façade). |
| `SolarCollectorIntegralCollectorStorage#solarCollectorPerformance` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | EPModel ICS collectors neither create nor expose their `IntegralCollectorStorageParameters` object; the getter shim creates and links one when missing, and the setter writes the pointer. |
| `Space#changeTransformation(transformation)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native method returns false. Part of the [virtual space transformation](#recurring-terms). Shim keeps building-coordinate geometry unchanged by re-expressing the relative vertices in the new transformation. |
| `Space#clone` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native method (inherited from `IdfObject`) copies only the Space and does not add it to the model. Shim clones the space with its surfaces and subsurfaces into the model, plus features and the virtual transformation; adjacent-surface references are not remapped. |
| `Space#floorArea` | Yes | Yes | `resources/constructions.rb` |  |
| `Space#multiplier` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim returns the thermal zone's multiplier, like OpenStudio 3.12. |
| `Space#name` | Yes | Yes | `resources/constructions.rb` |  |
| `Space#remove` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native methods remove only the object; shims also remove children like OpenStudio 3.x (a space's surfaces and interior partitions, a surface's subsurfaces). |
| `Space#setName` | Yes | Yes | `resources/geometry.rb` |  |
| `Space#setPartofTotalFloorArea(false)` |  |  | `resources/geometry.rb` | Missing EPModel method (EnergyPlus Space has no such field); called only by the OpenStudio 3.12 branch for unconditioned spaces. Under EPModel those spaces count toward total floor area in EnergyPlus. Remaining work: shim it through the EnergyPlus Zone `Part of Total Floor Area` field. |
| `Space#setSpaceType(space_type)` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | EPModel Space has no SpaceType reference, and EPModel SpaceType objects (IDD `SpaceList`) are not found by `Model#getSpaceType`; shim keeps the SpaceType handle as a process-local feature and the objects by handle. |
| `Space#setThermalZone` | Yes | Yes | `resources/geometry.rb` |  |
| `Space#setTransformation(transformation)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native setter returns false and the getter is always identity. Part of the [virtual space transformation](#recurring-terms). |
| `Space#setVolume` | Yes | Yes | `resources/geometry.rb` |  |
| `Space#setXOrigin` |  |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| `Space#setYOrigin` |  |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| `Space#setZOrigin` |  |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Setting an origin changes the translation without moving the relative vertices; used by `merge_unit_models` and BuildResidentialHPXML. |
| `Space#spaceType` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | EPModel Space has no SpaceType reference, and EPModel SpaceType objects (IDD `SpaceList`) are not found by `Model#getSpaceType`; shim keeps the SpaceType handle as a process-local feature and the objects by handle. |
| `Space#surfaces` | Yes | Yes | `resources/airflow.rb` |  |
| `Space#thermalZone` | Yes | Yes | `resources/constructions.rb`, `resources/geometry.rb`, `resources/hvac.rb` |  |
| `Space#transformation` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native setter returns false and the getter is always identity. Part of the [virtual space transformation](#recurring-terms). |
| `Space#xOrigin` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| `Space#yOrigin` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| `Space#zOrigin` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Part of the [virtual space transformation](#recurring-terms). Returns the virtual transformation's translation. |
| `Space.fromFloorPrint(polygon, height, model)` | Yes |  | `resources/geometry.rb`, `resources/airflow.rb`, `resources/epmodel.rb` | EPModel default-names new surfaces `Building Surface Detailed N`; shims name them `Surface N` (lowest unused N) like OpenStudio 3.12. The names appear in EnergyPlus output variable keys (`ReportSimulationOutput` `test_timeseries_energyplus_output_variables`), including `createAdjacentSurface` `<name> Reversed` copies made before the original is renamed. |
| `Space.new(model)` | Yes | Yes | `resources/geometry.rb` |  |
| `SpaceInfiltrationDesignFlowRate#name` | Yes | Yes | `resources/airflow.rb` |  |
| `SpaceInfiltrationDesignFlowRate#setAirChangesperHour` | Yes | Yes | `resources/model.rb` |  |
| `SpaceInfiltrationDesignFlowRate#setConstantTermCoefficient` | Yes | Yes | `resources/model.rb` |  |
| `SpaceInfiltrationDesignFlowRate#setName` | Yes | Yes | `resources/model.rb` |  |
| `SpaceInfiltrationDesignFlowRate#setSchedule` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims write the `Zone or ZoneList or Space or SpaceList Name` and `Schedule Name` object references. |
| `SpaceInfiltrationDesignFlowRate#setSpace` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims write the `Zone or ZoneList or Space or SpaceList Name` and `Schedule Name` object references. |
| `SpaceInfiltrationDesignFlowRate#setTemperatureTermCoefficient` | Yes | Yes | `resources/model.rb` |  |
| `SpaceInfiltrationDesignFlowRate#setVelocitySquaredTermCoefficient` | Yes | Yes | `resources/model.rb` |  |
| `SpaceInfiltrationDesignFlowRate#setVelocityTermCoefficient` | Yes | Yes | `resources/model.rb` |  |
| `SpaceInfiltrationDesignFlowRate#space` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shares the space-load `space` shim that resolves `Zone or ZoneList or Space or SpaceList Name`. |
| `SpaceInfiltrationDesignFlowRate.new` | Yes | Yes | `resources/model.rb` |  |
| `SpaceInfiltrationEffectiveLeakageArea#setSchedule(schedule)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Class-level shim writes the `Schedule Name` pointer. |
| `SpaceInfiltrationEffectiveLeakageArea#setSpace(space)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Class-level shim writes the space pointer to the `Zone or Space Name` field. |
| `SpaceInfiltrationEffectiveLeakageArea.new(model)` | Yes | Yes | `resources/model.rb` |  |
| `SpaceType#setStandardsSpaceType` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Shim keeps the standards space type as a process-local feature. |
| `SpaceType#standardsSpaceType` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Shim keeps the standards space type as a process-local feature. |
| `StandardOpaqueMaterial#conductivity` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#density` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#name` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#roughness` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setConductivity` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setDensity` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setName` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setRoughness` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setSolarAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setSpecificHeat` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setThermalAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setThickness` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#setVisibleAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#solarAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#specificHeat` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#thermalAbsorptance` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial#thickness` | Yes | Yes | `resources/model.rb` |  |
| `StandardOpaqueMaterial.new(model)` | Yes | Yes | `resources/model.rb` |  |
| `SubSurface#addOverhang(depth, offset)` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel APIs; shim ports the OpenStudio 3.12 algorithm, creating a `Shading:Zone:Detailed` object (base surface: the window's surface) in a process-local shading group that records the space and shaded subsurface. Space shading surfaces move with the virtual space transformation. |
| `SubSurface#setConstruction` | Yes | Yes | `resources/constructions.rb` |  |
| `SubSurface#setName` | Yes | Yes | `resources/geometry.rb` |  |
| `SubSurface#setSubSurfaceType` | Yes | Yes | `resources/geometry.rb` |  |
| `SubSurface#setSurface` | Yes | Yes | `resources/geometry.rb` |  |
| `SubSurface#setVertices` | Yes | Yes | `resources/geometry.rb` |  |
| `SubSurface#shadingSurfaceGroups` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel APIs; shim ports the OpenStudio 3.12 algorithm, creating a `Shading:Zone:Detailed` object (base surface: the window's surface) in a process-local shading group that records the space and shaded subsurface. Space shading surfaces move with the virtual space transformation. |
| `SubSurface#subSurfaceType` | Yes | Yes | `resources/epmodel.rb` | Validates allowed types in the incident-solar multiplier constructor shim. |
| `SubSurface#vertices` | Yes | Yes | `resources/geometry.rb` |  |
| `SubSurface.new(vertices, model)` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/geometry.rb`, `resources/epmodel.rb` | EPModel defaults the subsurface type to `Window`; constructor shim applies the OpenStudio 3.x default (`Skylight` below 60 or at least 179 degrees tilt, otherwise `FixedWindow`), which BuildResidentialHPXML relies on to identify skylights. |
| `SubSurfaceVector#each` | Yes | Yes | `resources/geometry.rb` |  |
| `SubSurfaceVector#to_ary` |  |  | `resources/epmodel.rb` | Converts the native vector to an Array for existing `Array#+` use in `geometry.rb`. |
| `SupplyAirflowRatioField.fromCoolingRatio(cooling_ratio)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the cooling ratio and leaves the heating ratio for that speed as `Autosize`. |
| `SupplyAirflowRatioField.new(heating_ratio, cooling_ratio)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the optional heating and cooling ratios for the unitary performance shim. |
| `Surface#<=>` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface#adjacentFoundation` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Shim resolves the stored Kiva handle to a typed optional. |
| `Surface#adjacentSurface` | Yes | Yes | `resources/constructions.rb` |  |
| `Surface#construction` | Yes |  | `resources/constructions.rb`, `resources/epmodel.rb` | Native getter logs `Surface '...' and its adjacent surface '...' have different constructions.` whenever an interzone pair has different constructions, which is expected (the adjacent surface has the reverse construction) and which OpenStudio 3.12 doesn't log; the run.log check rejects it. Shim reads the `Construction Name` target directly. |
| `Surface#createAdjacentSurface` | Yes |  | `resources/geometry.rb`, `resources/model.rb`, `resources/epmodel.rb` | EPModel copies the construction to the new surface, so both sides reference the same construction and EnergyPlus warns that an interzone construction isn't reversed (whole SFA/MF building runs, where `merge_unit_models` links units after constructions are assigned). OpenStudio 3.12 resets the new surface's construction and its ForwardTranslator assigns the reverse; the shim assigns the new surface the original's `reverseConstruction` (see the `Construction#reverseConstruction` shim). Unlike 3.12, the reverse doesn't follow later construction changes on the original surface. |
| `Surface#createSurfacePropertyExposedFoundationPerimeter` |  |  | `resources/constructions.rb` | Shim creates and links the property through `Surface Name`. |
| `Surface#netArea` | Yes |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Native `PlanarSurface#netArea` returns the gross area without subtracting subsurfaces; shim subtracts each subsurface's `multiplier * grossArea`, matching OpenStudio 3.x. |
| `Surface#outsideBoundaryCondition` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface#remove` | Yes |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Native methods remove only the object; shims also remove children like OpenStudio 3.x (a space's surfaces and interior partitions, a surface's subsurfaces). |
| `Surface#setAdjacentFoundation(foundation)` |  |  | `resources/constructions.rb` | Shim sets the Kiva pointer and `OutsideBoundaryCondition`. |
| `Surface#setConstruction` | Yes | Yes | `resources/constructions.rb` |  |
| `Surface#setName` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface#setOutsideBoundaryCondition` | Yes | Yes | `resources/geometry.rb`, `resources/epmodel.rb` |  |
| `Surface#setSpace` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface#setSunExposure` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface#setSurfacePropertyOtherSideCoefficients(other_side_coefficients)` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Class-level shim sets the `Outside Boundary Condition Object` pointer and the `OtherSideCoefficients` boundary condition. |
| `Surface#setSurfaceType` | Yes |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | EPModel's IDD has no `RoofCeiling` key (only Floor, Wall, Ceiling, Roof) and rejects it; shim stores `RoofCeiling` as `Roof`, and the IDF export derives Roof or Ceiling from the boundary condition. |
| `Surface#setVertices` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface#setWindExposure` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface#splitSurfaceForSubSurfaces` |  |  | `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Missing EPModel API; shim ports the OpenStudio 3.x C++ algorithm using `Transformation.alignFace`, `joinAll`, `intersect`, `getArea`, and `pointInPolygon`. Vertex lists of the split surfaces can start at a different vertex than OpenStudio 3.x (same polygons). |
| `Surface#subSurfaces` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface#surfaceType` | Yes |  | `resources/geometry.rb`, `BuildResidentialHPXML/resources/geometry.rb`, `resources/epmodel.rb` | Shim reports EPModel `Roof` and `Ceiling` as the legacy `RoofCeiling` type that resource code compares against. |
| `Surface#tilt` | Yes | Yes | `resources/constructions.rb` |  |
| `Surface#vertices` | Yes | Yes | `resources/geometry.rb` |  |
| `Surface.new(vertices, model)` | Yes |  | `resources/geometry.rb`, `resources/airflow.rb`, `resources/epmodel.rb` | EPModel default-names new surfaces `Building Surface Detailed N`; shims name them `Surface N` (lowest unused N) like OpenStudio 3.12. The names appear in EnergyPlus output variable keys (`ReportSimulationOutput` `test_timeseries_energyplus_output_variables`), including `createAdjacentSurface` `<name> Reversed` copies made before the original is renamed. |
| `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1` | Yes | Yes | `resources/airflow.rb` |  |
| `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1Location` | Yes | Yes | `resources/airflow.rb` |  |
| `SurfacePropertyConvectionCoefficients#setConvectionCoefficient1Type` | Yes | Yes | `resources/airflow.rb` |  |
| `SurfacePropertyConvectionCoefficients.new(surface)` |  |  | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets the `Surface Name` reference. |
| `SurfacePropertyExposedFoundationPerimeter#setExposedPerimeterCalculationMethod` | Yes | Yes | `resources/epmodel.rb` |  |
| `SurfacePropertyExposedFoundationPerimeter#setTotalExposedPerimeter` | Yes | Yes | `resources/epmodel.rb` |  |
| `SurfacePropertyExposedFoundationPerimeter#surface` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the fields (returning the object, not an optional, like OpenStudio 3.12). |
| `SurfacePropertyExposedFoundationPerimeter.new(model)` | Yes | Yes | `resources/epmodel.rb` | Native object constructor used by the Surface shim. |
| `SurfacePropertyIncidentSolarMultiplier#incidentSolarMultiplierSchedule` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the fields (returning the object, not an optional, like OpenStudio 3.12). |
| `SurfacePropertyIncidentSolarMultiplier#setIncidentSolarMultiplier` | Yes | Yes | `resources/epmodel.rb` | Sets the legacy constructor's default value of 1.0. |
| `SurfacePropertyIncidentSolarMultiplier#setIncidentSolarMultiplierSchedule` |  |  | `resources/constructions.rb`, `resources/epmodel.rb` | Compatibility shim writes the schedule reference. |
| `SurfacePropertyIncidentSolarMultiplier#setSubSurface` |  |  | `resources/epmodel.rb` | Compatibility shim writes the subsurface reference. |
| `SurfacePropertyIncidentSolarMultiplier#subSurface` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Missing EPModel getters; shims resolve the fields (returning the object, not an optional, like OpenStudio 3.12). |
| `SurfacePropertyIncidentSolarMultiplier.new(subsurface)` |  |  | `resources/constructions.rb` | Constructor overload supplied by the compatibility shim. |
| `SurfacePropertyIncidentSolarMultiplier.new(model)` | Yes | Yes | `resources/epmodel.rb` | Native constructor used by the subsurface overload. |
| `SurfacePropertyOtherSideCoefficients#setConstantTemperatureSchedule(schedule)` |  |  | `resources/geometry.rb`, `resources/epmodel.rb` | Class-level shim writes the `Constant Temperature Schedule Name` pointer. |
| `SurfacePropertyOtherSideCoefficients.new(model)` | Yes | Yes | `resources/geometry.rb` |  |
| `TableIndependentVariable#setExtrapolationMethod` | Yes | Yes | `resources/model.rb` |  |
| `TableIndependentVariable#setMaximumValue` | Yes | Yes | `resources/model.rb` |  |
| `TableIndependentVariable#setMinimumValue` | Yes | Yes | `resources/model.rb` |  |
| `TableIndependentVariable#setName` | Yes | Yes | `resources/model.rb` |  |
| `TableIndependentVariable#setValues` | Yes | Yes | `resources/model.rb` |  |
| `TableIndependentVariable.new` | Yes | Yes | `resources/model.rb` |  |
| `TableLookup#addIndependentVariable` | Yes | Yes | `resources/model.rb` |  |
| `TableLookup#independentVariables` | Yes |  | tests, `resources/epmodel.rb` | Used by unit tests. EPModel returns a SWIG vector with no Ruby accessors; shim returns an Array built from the `Independent Variable List Name` target. |
| `TableLookup#setMinimumOutput` | Yes | Yes | `resources/model.rb` |  |
| `TableLookup#setName` | Yes | Yes | `resources/model.rb` |  |
| `TableLookup#setOutputValues` | Yes | Yes | `resources/model.rb` |  |
| `TableLookup.new` | Yes | Yes | `resources/model.rb` |  |
| `ThermalZone#floorArea` |  |  | `ReportSimulationOutput/measure.rb`, `resources/epmodel.rb` | Shim sums the `floorArea` of spaces assigned to the zone, matching the legacy ThermalZone API. |
| `ThermalZone#isPlenum` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Shim checks return and supply plenum objects for a matching ThermalZone reference. |
| `ThermalZone#name` | Yes | Yes | `resources/hvac.rb` |  |
| `ThermalZone#returnAirModelObjects` | Yes | Yes | `resources/airflow.rb` |  |
| `ThermalZone#sequentialCoolingFractionSchedule(equipment)` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim delegates to the zone's `ZoneHVACEquipmentList` getters. |
| `ThermalZone#sequentialHeatingFractionSchedule(equipment)` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. Shim delegates to the zone's `ZoneHVACEquipmentList` getters. |
| `ThermalZone#setMultiplier` | Yes | Yes | `resources/geometry.rb` |  |
| `ThermalZone#setName` | Yes | Yes | `resources/geometry.rb` |  |
| `ThermalZone#setReturnPlenum` | Yes | Yes | `resources/airflow.rb` |  |
| `ThermalZone#setSequentialCoolingFractionSchedule(equipment, schedule)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim resolves the zone's `ZoneHVACEquipmentConnections` and delegates to its native equipment-list setter. |
| `ThermalZone#setSequentialHeatingFractionSchedule(equipment, schedule)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim resolves the zone's `ZoneHVACEquipmentConnections` and delegates to its native equipment-list setter. |
| `ThermalZone#setThermostatSetpointDualSetpoint` | Yes | Yes | `resources/hvac.rb` |  |
| `ThermalZone#setVolume` | Yes | Yes | `resources/geometry.rb` |  |
| `ThermalZone#spaces` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim filters `Model#getSpaces` by the Space's typed ThermalZone reference. |
| `ThermalZone#thermostatSetpointDualSetpoint` | Yes | Yes | `resources/constructions.rb` |  |
| `ThermalZone#zoneMixing` |  |  | `resources/output.rb`, `resources/epmodel.rb` | Used by `--add-component-loads`. Shim selects `Model#getZoneMixings` whose receiving or source zone reference is this zone, matching OpenStudio 3.x. |
| `ThermalZone.new(model)` | Yes | Yes | `resources/geometry.rb` |  |
| `ThermostatSetpointDualSetpoint#coolingSetpointTemperatureSchedule` | Yes | Yes | `resources/constructions.rb` |  |
| `ThermostatSetpointDualSetpoint#heatingSetpointTemperatureSchedule` | Yes | Yes | `resources/constructions.rb` |  |
| `ThermostatSetpointDualSetpoint#setCoolingSetpointTemperatureSchedule` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim propagates type limits inferred by the native thermostat setter to the ruleset's day schedules. |
| `ThermostatSetpointDualSetpoint#setHeatingSetpointTemperatureSchedule` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Shim propagates type limits inferred by the native thermostat setter to the ruleset's day schedules. |
| `ThermostatSetpointDualSetpoint#setName` | Yes | Yes | `resources/hvac.rb` |  |
| `ThermostatSetpointDualSetpoint#setTemperatureDifferenceBetweenCutoutAndSetpoint` | Yes | Yes | `resources/hvac.rb` |  |
| `ThermostatSetpointDualSetpoint.new(model)` | Yes | Yes | `resources/hvac.rb` |  |
| `Timestep#setNumberOfTimestepsPerHour` | Yes | Yes | `resources/simcontrols.rb` |  |
| `UnitarySystemPerformanceMultispeed#addSupplyAirflowRatioField(field)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade collects per-speed ratios for serialization into extensible groups. |
| `UnitarySystemPerformanceMultispeed#setSingleModeOperation(value)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the setting for serialization into the EnergyPlus object. |
| `UnitarySystemPerformanceMultispeed.new(model)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Compatibility façade stores the mode and supply-airflow ratio fields; EPModel lacks this class. |
| `WaterHeaterHeatPumpWrappedCondenser.new(model, coil, tank, fan, setpoint_schedule, availability_schedule)` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim creates the wrapper and attaches the supplied components and schedules without constructing unused defaults. |
| `WaterHeaterMixed#addToNode(node)` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | When moving a tank from its own supply branch to another tank's outlet on the same loop, the shim removes the original branch before native insertion so no empty branch remains. Export normalization then synchronizes the preheat tank's outlet with the branch. |
| `WaterHeaterMixed#ambientTemperatureSchedule` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#heaterFuelType` | Yes | Yes | `resources/output.rb` |  |
| `WaterHeaterMixed#heaterMaximumCapacity` | Yes | Yes | `resources/output.rb` |  |
| `WaterHeaterMixed#name` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setAmbientTemperatureIndicator` | Yes | Yes | `resources/waterheater.rb` | Works for indoor tanks; for `Outdoors`, [Direct IDF Export Normalization](#direct-idf-export-normalization) adds the outdoor air node the legacy ForwardTranslator declares. |
| `WaterHeaterMixed#setAmbientTemperatureThermalZone` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setDeadbandTemperatureDifference` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setHeaterControlType` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setHeaterFuelType` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setHeaterMaximumCapacity` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setHeaterMinimumCapacity` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setHeaterThermalEfficiency` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setMaximumTemperatureLimit` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setName` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOffCycleLossCoefficienttoAmbientTemperature` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOffCycleLossFractiontoThermalZone` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOffCycleParasiticFuelConsumptionRate` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOffCycleParasiticFuelType` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOffCycleParasiticHeatFractiontoTank` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOnCycleLossCoefficienttoAmbientTemperature` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOnCycleLossFractiontoThermalZone` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOnCycleParasiticFuelConsumptionRate` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOnCycleParasiticFuelType` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setOnCycleParasiticHeatFractiontoTank` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setpointTemperatureSchedule` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setSetpointTemperatureSchedule` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed#setTankVolume` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterMixed.new` | Yes | Yes | `resources/waterheater.rb` |  |
| `WaterHeaterStratified#addToNode(node)` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | When moving a tank from its own supply branch to another tank's outlet on the same loop, the shim removes the original branch before native insertion so no empty branch remains. Export normalization then synchronizes the preheat tank's outlet with the branch. |
| `WaterHeaterStratified#heater1SetpointTemperatureSchedule` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim unwraps the native optional to match the legacy schedule getter. |
| `WaterHeaterStratified#heater2SetpointTemperatureSchedule` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim unwraps the native optional to match the legacy schedule getter. |
| `WaterUseConnections#addWaterUseEquipment` | Yes | Yes | `resources/model.rb` |  |
| `WaterUseConnections#waterUseEquipment` | Yes |  | `resources/waterheater.rb`, `resources/epmodel.rb` | The native vector is not iterable from Ruby. The override resolves each equipment reference at group-local field index 0, not the parent field index, so the combi source-pump EMS includes water draws. |
| `WaterUseConnections.new` | Yes | Yes | `resources/hotwater_appliances.rb` |  |
| `WaterUseEquipment#endUseSubcategory` | Yes | Yes | `resources/output.rb` |  |
| `WaterUseEquipment#flowRateFractionSchedule` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim resolves the flow-rate fraction schedule pointer and returns an optional schedule. |
| `WaterUseEquipment#multiplier` |  |  | tests, `resources/epmodel.rb` | Used by unit tests. EnergyPlus space loads have no multiplier field and HPXML sets none, so shims return OpenStudio 3.12's default of 1. |
| `WaterUseEquipment#setFlowRateFractionSchedule(schedule)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Shim writes the `Flow Rate Fraction Schedule Name` pointer. |
| `WaterUseEquipment#setName` | Yes | Yes | `resources/model.rb` |  |
| `WaterUseEquipment#targetTemperatureSchedule` |  |  | `resources/waterheater.rb`, `resources/epmodel.rb` | Shim resolves the target-temperature schedule pointer. An unset pointer returns an empty optional, preserving the combi EMS fallback to the heater setpoint schedule. |
| `WaterUseEquipment#waterUseEquipmentDefinition` |  |  | `resources/epmodel.rb`, `resources/output.rb` | EPModel objects carry the definition fields, so the shim returns the object itself (see `ElectricEquipment#electricEquipmentDefinition`). |
| `WaterUseEquipment.new(definition)` |  |  | `resources/model.rb`, `resources/internal_gains.rb`, `resources/epmodel.rb` | Shims return the underlying EPModel object held by the definition façade. |
| `WaterUseEquipmentDefinition#setEndUseSubcategory` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| `WaterUseEquipmentDefinition#setName` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| `WaterUseEquipmentDefinition#setPeakFlowRate` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| `WaterUseEquipmentDefinition#setTargetTemperatureSchedule` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| `WaterUseEquipmentDefinition.new(model)` |  |  | `resources/model.rb`, `resources/epmodel.rb` | Definition façade creates the underlying EPModel WaterUseEquipment object and delegates to it. |
| `WeatherFile.setWeatherFile(model, epw_file)` |  |  | `resources/location.rb`, `BuildResidentialHPXML/measure.rb` | Called only when `Version::UseEPModel` is false. For EPModel, `meta_measure.rb` retains the EPW path through runner reset and passes it to EnergyPlus with `-w`. |
| `YearDescription#assumedYear` |  |  | `resources/schedules.rb`, tests, `resources/epmodel.rb` | Façade reads the RunPeriod `Begin Year` (2009, OpenStudio's default, when unset). |
| `YearDescription#calendarYear` |  |  | `resources/schedules.rb`, tests, `resources/epmodel.rb` | Façade reads the RunPeriod `Begin Year` (2009, OpenStudio's default, when unset). |
| `YearDescription#setCalendarYear` |  |  | `resources/location.rb`, `resources/epmodel.rb` | Façade writes the RunPeriod `Begin Year`; `Location.apply_year` still uses its EPModel branch (see `Model#getYearDescription`). |
| `ZoneCapacitanceMultiplierResearchSpecial#setHumidityCapacityMultiplier` | Yes | Yes | `resources/simcontrols.rb` |  |
| `ZoneCapacitanceMultiplierResearchSpecial#setTemperatureCapacityMultiplier` | Yes | Yes | `resources/simcontrols.rb` |  |
| `ZoneHVACBaseboardConvectiveElectric#efficiency` | Yes |  | tests, `resources/epmodel.rb` | EPModel returns an `OptionalDouble`; shim returns a double (EnergyPlus default 1.0) as 3.12 does. |
| `ZoneHVACBaseboardConvectiveWater#addToThermalZone` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | Called by `add_baseboard_coil_to_plant_loop` under EPModel, before the coil is added to the plant loop (see `PlantLoop#addDemandBranchForComponent`). |
| `ZoneHVACBaseboardConvectiveWater#heatingCoil` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel stores the baseboard coil as a transient child, so the EPModel branch attaches the baseboard to the zone before adding its child coil to the plant loop. The legacy branch continues attaching the original coil object. |
| `ZoneHVACDehumidifierDX#setAvailabilitySchedule(schedule)` | Yes |  | `resources/hvac.rb`, `resources/epmodel.rb` | EPModel's native setter does not preserve the schedule pointer; a class-level override writes the `Availability Schedule Name` pointer directly. |
| `ZoneHVACFourPipeFanCoil.new(model, schedule, fan, cooling_coil, heating_coil)` |  |  | `resources/hvac.rb`, `resources/epmodel.rb` | Class-level shim calls EPModel's model-only constructor, then sets the availability schedule, supply fan, cooling coil, and heating coil. EPModel creates the fan coil's `OutdoorAir:Mixer` and declares its OA node in an `OutdoorAir:NodeList`, which needs [rename tracking](#recurring-terms); otherwise [unit merging](#recurring-terms) leaves the entry stale and EnergyPlus reports a severe node connection error. OpenStudio 3.12 creates the list during forward translation, after renaming. |
| `ZoneMixing#name` | Yes | Yes | `resources/airflow.rb` |  |
| `ZoneMixing#setName` | Yes | Yes | `resources/airflow.rb` |  |
| `ZoneMixing#setSourceZone(zone)` |  |  | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets `Zone or Space Name`, and the setter writes `Source Zone or Space Name`. Unlike 3.12 (which assigns `alwaysOnContinuousSchedule`), the EPModel `Schedule Name` is left blank, which EnergyPlus treats as always on; the flow rate is EMS-actuated either way. |
| `ZoneMixing.new(zone)` |  |  | `resources/airflow.rb`, `resources/epmodel.rb` | EPModel's constructor takes only a model; shim creates the object and sets `Zone or Space Name`, and the setter writes `Source Zone or Space Name`. Unlike 3.12 (which assigns `alwaysOnContinuousSchedule`), the EPModel `Schedule Name` is left blank, which EnergyPlus treats as always on; the flow rate is EMS-actuated either way. |
