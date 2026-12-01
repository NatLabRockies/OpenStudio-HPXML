# frozen_string_literal: true

require 'date'
require 'forwardable'
require_relative 'version'

if Version::UseEPModel
  module EPModelCompatibility
    OpenStudio.send(:remove_const, :Model)
    OpenStudio.const_set(:Model, OpenStudio::EPModel)

    # --------------------------------------------------------------------------------------------------------------------
    # Shared helpers and process-local state
    # --------------------------------------------------------------------------------------------------------------------

    # Process-local state for EPModel API gaps, keyed by handle strings (shading groups by group id). The Model#addObjects
    # shim copies FeaturesByHandle and SpaceTransformations entries to the copied objects and remaps
    # ShadingGroupSpaceHandles; before copying, it uses the rename-tracking tables to refresh plain-text name fields that
    # EPModel doesn't update when prefix_object_names renames the referenced object.
    FeaturesByHandle = {} # object => { feature name => value } (additionalProperties adapter)
    SpaceTransformations = {} # space => virtual OpenStudio::Transformation
    SpaceTypesByHandle = {} # space type => SpaceType (Space#setSpaceType)
    MultiSpeedCoilStages = {} # DX coil => [StageData] (addStage/stages; not copied by addObjects)
    ShadingGroupNames = {} # shading group id => name
    ShadingGroupSpaceHandles = {} # shading group id => space (window overhangs)
    ShadingGroupShadedSubSurfaceHandles = {} # shading group id => shaded subsurface
    ActuatedComponentHandles = {} # EMS actuator => actuated component (rename tracking)
    TrendVariableEMSObjectHandles = {} # EMS trend variable => EMS variable object (rename tracking)
    OutputVariableProgramHandles = {} # EMS output variable => EMS program or subroutine (rename tracking)
    OutdoorAirNodeListNodeHandles = {} # OutdoorAir:NodeList => { extensible group index => node } (rename tracking)

    def self.set_pointer(object, field_name, target)
      field_index = object.iddObject.getFieldIndex(field_name)
      field_index.is_initialized && object.setPointer(field_index.get, target.handle)
    end

    def self.get_schedule(object, field_name)
      field_index = object.iddObject.getFieldIndex(field_name)
      return OpenStudio::EPModel::OptionalSchedule.new unless field_index.is_initialized

      target = object.getTarget(field_index.get)
      return OpenStudio::EPModel::OptionalSchedule.new unless target.is_initialized

      target.get.to_Schedule
    end

    # Defines each missing setter (method name => field name, or [field name, schedule type limits]) as a write of
    # that object reference field. With type limits, it first supplies OpenStudio 3.12's legacy limits when the schedule
    # has none. With strict: true, it raises instead of returning false.
    def self.define_pointer_setters(object_class, setters, strict: false)
      setters.each do |method_name, (field_name, limits)|
        next if object_class.method_defined?(method_name)

        object_class.define_method(method_name) do |target|
          EPModelCompatibility.set_default_schedule_type_limits(target, limits) unless limits.nil?
          next true if EPModelCompatibility.set_pointer(self, field_name, target)
          raise "Could not set #{field_name} for '#{name}'." if strict

          false
        end
      end
    end

    # Defines each missing getter (method name => [field name, cast, empty optional class]) as the object reference
    # field's target cast to its type, or an empty optional. Without a cast, the getter returns the raw target optional.
    def self.define_target_getters(object_class, getters)
      getters.each do |method_name, (field_name, cast, empty_optional_class)|
        next if object_class.method_defined?(method_name)

        object_class.define_method(method_name) do
          target = getTarget(iddObject.getFieldIndex(field_name).get)
          next target if cast.nil?

          target.is_initialized ? target.get.send(cast) : empty_optional_class.new
        end
      end
    end

    # Appends an extensible group with the given values (numbers as doubles), removing it if any field can't be set.
    def self.push_extensible_group(object, values)
      group = object.pushExtensibleGroup
      fields_set = values.each_with_index.all? do |value, index|
        value.is_a?(Numeric) ? group.setDouble(index, value) : group.setString(index, value.to_s)
      end
      object.eraseExtensibleGroup(group.groupIndex) unless fields_set
      fields_set
    end

    # Exposes compatibility classes under OpenStudio::EPModel (aliased as OpenStudio::Model) where EPModel lacks them.
    def self.expose_classes(*class_names)
      class_names.each do |class_name|
        next if OpenStudio::EPModel.const_defined?(class_name, false)

        OpenStudio::EPModel.const_set(class_name, const_get(class_name))
      end
    end

    # The objects (surfaces, interior partition surfaces, ...) whose space is the given space.
    def self.objects_in_space(objects, space)
      objects.select do |object|
        object_space = object.space
        object_space.is_initialized && object_space.get.handle.to_s == space.handle.to_s
      end
    end

    # The zone's ZoneHVAC:EquipmentList, or nil when the zone has no equipment connections.
    def self.zone_equipment_list(thermal_zone)
      connections = thermal_zone.model.getZoneHVACEquipmentConnectionss.find do |connection|
        connection.thermalZone.handle.to_s == thermal_zone.handle.to_s
      end
      connections&.zoneHVACEquipmentList
    end

    def self.clone_model_object(object, model)
      cloned_object = model.addObject(object.idfObject.clone(false))
      raise "Could not clone #{object.iddObject.name} '#{object.name}'." unless cloned_object.is_initialized

      return cloned_object.get
    end

    def self.set_default_schedule_type_limits(schedule, limits_name)
      return if schedule.scheduleTypeLimits.is_initialized

      limits = schedule.model.getScheduleTypeLimitss.find { |candidate| candidate.name.to_s == limits_name }
      if limits.nil?
        limits = OpenStudio::EPModel::ScheduleTypeLimits.new(schedule.model)
        raise "Could not name schedule type limits '#{limits_name}'." unless limits.setName(limits_name)
        raise "Could not set lower limit for '#{limits_name}'." unless limits.setLowerLimitValue(0)

        if limits_name == 'Fractional'
          raise "Could not set upper limit for '#{limits_name}'." unless limits.setUpperLimitValue(1)
        elsif limits_name == 'ActivityLevel'
          raise "Could not set unit type for '#{limits_name}'." unless limits.setUnitType('ActivityLevel')
        else
          raise "Unexpected schedule type limits '#{limits_name}'."
        end
        raise "Could not set numeric type for '#{limits_name}'." unless limits.setNumericType('Continuous')
      end
      raise "Could not set schedule type limits on '#{schedule.name}'." unless schedule.setScheduleTypeLimits(limits)
    end

    class AdditionalProperties
      def self.for_object(object)
        return new(FeaturesByHandle[object.handle.to_s] ||= {})
      end

      # Copies features to an object added to another model (handles change when objects are copied).
      def self.copy_features(from_object, to_object)
        features = FeaturesByHandle[from_object.handle.to_s]
        return if features.nil? || features.empty?

        FeaturesByHandle[to_object.handle.to_s] = features.dup
      end

      def initialize(features)
        @features = features
      end

      def setFeature(name, value)
        if not [String, Integer, Float, TrueClass, FalseClass].any? { |value_class| value.is_a?(value_class) }
          raise TypeError, "Unsupported feature value type: #{value.class}"
        end

        if value.is_a?(String)
          value = value.dup
        end
        @features[name] = value
        return true
      end

      { getFeatureAsString: [[String], OpenStudio::OptionalString],
        getFeatureAsInteger: [[Integer], OpenStudio::OptionalInt],
        getFeatureAsDouble: [[Float], OpenStudio::OptionalDouble],
        getFeatureAsBoolean: [[TrueClass, FalseClass], OpenStudio::OptionalBool] }.each do |method_name, (value_classes, optional_class)|
        define_method(method_name) do |name|
          value = @features[name]
          if value_classes.any? { |value_class| value.is_a?(value_class) }
            return optional_class.new(value)
          end

          return optional_class.new
        end
      end
    end

    # Minimal optional wrapper for façades that have no SWIG optional type.
    class OptionalFacade
      def initialize(value = nil)
        @value = value
      end

      def is_initialized
        !@value.nil?
      end

      def empty?
        @value.nil?
      end

      def get
        raise 'Optional not initialized' if @value.nil?

        @value
      end
    end

    [OpenStudio::WorkspaceObject, OpenStudio::EPModel::ModelObject].each do |object_class|
      next if object_class.method_defined?(:additionalProperties)

      object_class.define_method(:additionalProperties) do
        EPModelCompatibility::AdditionalProperties.for_object(self)
      end
    end

    # --------------------------------------------------------------------------------------------------------------------
    # Geometry: spaces, surfaces, subsurfaces, shading, foundations, and surface properties
    # --------------------------------------------------------------------------------------------------------------------

    # EPModel spaces have no transformation (origin), and Space#setTransformation/changeTransformation return false.
    # Emulate OpenStudio 3.x: keep a virtual transformation per space handle, with surface vertices relative to it.
    # Model.intersectSurfaces/matchSurfaces work in building coordinates, and Model#toIdfFile applies the
    # transformations to the vertices first, as the legacy ForwardTranslator does.
    def self.space_transformation(space)
      SpaceTransformations[space.handle.to_s] || OpenStudio::Transformation.new
    end

    def self.set_space_transformation(space_or_handle, transformation)
      handle = space_or_handle.respond_to?(:handle) ? space_or_handle.handle.to_s : space_or_handle.to_s
      SpaceTransformations[handle] = transformation
    end

    def self.identity_transformation?(transformation)
      matrix = transformation.matrix
      (0..3).all? { |i| (0..3).all? { |j| (matrix[i, j] - (i == j ? 1.0 : 0.0)).abs < 1e-12 } }
    end

    # Surfaces, subsurfaces, and interior partition surfaces (except area-only internal mass) in the space.
    def self.space_planar_surfaces(space)
      surfaces = objects_in_space(space.model.getSurfaces, space)
      planar_surfaces = surfaces + surfaces.flat_map { |surface| surface.subSurfaces.to_a }
      planar_surfaces += objects_in_space(space.model.getInteriorPartitionSurfaces, space)
      planar_surfaces += space_shading_surfaces(space)
      planar_surfaces.select { |planar_surface| planar_surface.vertices.size >= 3 }
    end

    def self.transform_space_vertices(space, transformation)
      return true if identity_transformation?(transformation)

      space_planar_surfaces(space).all? { |planar_surface| planar_surface.setVertices(transformation * planar_surface.vertices) }
    end

    def self.apply_space_transformations(model)
      model.getSpaces.each do |space|
        transformation = space_transformation(space)
        next if identity_transformation?(transformation)

        raise "Could not apply transformation to space '#{space.name}'." unless transform_space_vertices(space, transformation)

        set_space_transformation(space, OpenStudio::Transformation.new)
      end
    end

    # EPModel default-names new surfaces "Building Surface Detailed N"; like OpenStudio 3.12, name them "Surface N"
    # (lowest unused N), since the names carry into EnergyPlus output variable keys (and createAdjacentSurface's
    # "<name> Reversed" copies made before a surface is renamed).
    def self.apply_legacy_default_surface_name(surface)
      return unless surface.nameString.match?(/\ABuilding Surface Detailed \d+\z/)

      number = 1
      number += 1 while surface.model.getObjectByTypeAndName(OpenStudio::EPModel::Surface.iddObjectType, "Surface #{number}").is_initialized
      surface.setName("Surface #{number}")
    end

    class ShadingSurface
      def initialize(object)
        @object = object
      end

      def idfObject
        @object
      end

      def handle
        @object.handle
      end

      def name
        OpenStudio::OptionalString.new(@object.nameString)
      end

      def setName(name)
        @object.setName(name)
      end

      def setShadingSurfaceGroup(group)
        AdditionalProperties.for_object(@object).setFeature('EPModelCompatibility:ShadingGroupId', group.id)
      end

      def additionalProperties
        AdditionalProperties.for_object(@object)
      end

      def vertices
        vertices = OpenStudio::Point3dVector.new
        @object.extensibleGroups.each do |group|
          coordinates = (0..2).map do |index|
            value = group.getDouble(index)
            next unless value.is_initialized

            value.get
          end
          next if coordinates.any?(&:nil?)

          vertices << OpenStudio::Point3d.new(*coordinates)
        end
        vertices
      end

      def setVertices(vertices)
        @object.clearExtensibleGroups
        return true if vertices.all? { |vertex| EPModelCompatibility.push_extensible_group(@object, [vertex.x, vertex.y, vertex.z]) }

        @object.clearExtensibleGroups
        false
      end
    end

    # EPModel has no ShadingSurface/ShadingSurfaceGroup, and EnergyPlus has no shading group object. Like the legacy
    # ForwardTranslator for building shading groups, create Shading:Building:Detailed objects, and track each group
    # (name) process-locally by an id that its surfaces store as a feature (copied by the addObjects shim).
    class DetailedShadingSurfaceGroup
      attr_reader :id

      def initialize(model, id)
        @model = model
        @id = id
      end

      def name
        OpenStudio::OptionalString.new(ShadingGroupNames[@id].to_s)
      end

      def setName(name)
        ShadingGroupNames[@id] = name.to_s
        true
      end

      def space
        space_handle = ShadingGroupSpaceHandles[@id]
        return OpenStudio::EPModel::OptionalSpace.new if space_handle.nil?

        @model.getSpace(OpenStudio.toUUID(space_handle))
      end

      def shadingSurfaces
        EPModelCompatibility.detailed_shading_objects(@model).filter_map do |object|
          group_id = AdditionalProperties.for_object(object).getFeatureAsString('EPModelCompatibility:ShadingGroupId')
          ShadingSurface.new(object) if group_id.is_initialized && group_id.get == @id
        end
      end

      def shadesSubSurface?(subsurface)
        ShadingGroupShadedSubSurfaceHandles[@id] == subsurface.handle.to_s
      end
    end

    # Building shading (ShadingSurface.new shim) and space shading (SubSurface#addOverhang shim) objects.
    def self.detailed_shading_objects(model)
      ['Shading_Building_Detailed', 'Shading_Zone_Detailed'].flat_map do |type|
        model.getObjectsByType(OpenStudio::IddObjectType.new(type)).to_a
      end
    end

    def self.shading_group_id(object)
      group_id = AdditionalProperties.for_object(object).getFeatureAsString('EPModelCompatibility:ShadingGroupId')
      group_id.is_initialized ? group_id.get : nil
    end

    # Shading surfaces of groups attached to the space; these move with the space transformation, as in OpenStudio 3.12.
    def self.space_shading_surfaces(space)
      space_handle = space.handle.to_s
      detailed_shading_objects(space.model).filter_map do |object|
        group_id = shading_group_id(object)
        ShadingSurface.new(object) if (not group_id.nil?) && ShadingGroupSpaceHandles[group_id] == space_handle
      end
    end

    CustomBlock = Struct.new(:material, :depth, :xPosition, :zPosition)

    class InternalMassDefinition
      def initialize(model)
        vertices = [OpenStudio::Point3d.new(0, 0, 0),
                    OpenStudio::Point3d.new(1, 0, 0),
                    OpenStudio::Point3d.new(1, 1, 0),
                    OpenStudio::Point3d.new(0, 1, 0)]
        @surface = OpenStudio::EPModel::InteriorPartitionSurface.new(vertices, model)
      end

      def setName(name)
        @surface.setName(name)
      end

      def setSurfaceArea(area)
        @surface.setSurfaceArea(area)
      end

      def setSpace(space)
        EPModelCompatibility.set_pointer(@surface, 'Space or SpaceList Name', space)
      end

      def setConstruction(construction)
        @surface.setConstruction(construction)
      end

      def adjacentSurface
        OpenStudio::EPModel::OptionalSurface.new
      end

      def name
        @surface.name
      end
    end

    class InternalMass
      def initialize(definition)
        @definition = definition
      end

      def setName(name)
        @definition.setName(name)
      end

      def setSpace(space)
        @definition.setSpace(space)
      end

      def internalMassDefinition
        @definition
      end
    end

    expose_classes(:InternalMassDefinition, :InternalMass)

    # EPModel InteriorPartitionSurface objects are exported as EnergyPlus InternalMass objects.
    [:getInternalMassDefinitions, :getInternalMasss].each do |method_name|
      next if OpenStudio::EPModel::Model.method_defined?(method_name)

      OpenStudio::EPModel::Model.define_method(method_name) do
        getInteriorPartitionSurfaces
      end
    end

    OpenStudio::EPModel::Surface.singleton_class.prepend(Module.new do
      def new(*args)
        surface = super
        EPModelCompatibility.apply_legacy_default_surface_name(surface)
        surface
      end
    end)

    native_from_floor_print = OpenStudio::EPModel::Space.method(:fromFloorPrint)
    OpenStudio::EPModel::Space.define_singleton_method(:fromFloorPrint) do |*args|
      space = native_from_floor_print.call(*args)
      space.get.surfaces.each { |surface| EPModelCompatibility.apply_legacy_default_surface_name(surface) } if space.is_initialized
      space
    end

    # EPModel has no ConstructionBase#uFactor. Like OpenStudio 3.12, return 1 / (film resistance + the layers' thermal
    # resistances) for opaque layered constructions, the glazing U-factor for a single simple glazing layer, and an empty
    # optional otherwise (e.g., no layers).
    unless OpenStudio::EPModel::ConstructionBase.method_defined?(:uFactor)
      OpenStudio::EPModel::ConstructionBase.define_method(:uFactor) do |film_resistance|
        layered = to_LayeredConstruction
        layers = layered.is_initialized ? layered.get.layers.to_a : []
        next OpenStudio::OptionalDouble.new if layers.empty?

        opaque_layers = layers.map(&:to_OpaqueMaterial)
        if opaque_layers.all?(&:is_initialized)
          next OpenStudio::OptionalDouble.new(1.0 / (film_resistance + opaque_layers.sum { |layer| layer.get.thermalResistance }))
        end

        glazing = layers.size == 1 ? layers[0].to_SimpleGlazing : nil
        glazing&.is_initialized ? OpenStudio::OptionalDouble.new(glazing.get.uFactor) : OpenStudio::OptionalDouble.new
      end
    end

    # EPModel has no Construction#reverseConstruction. Like OpenStudio 3.12, return the construction itself when its
    # layers are symmetric, else an existing construction with the reversed layers, else a new "<name> Reversed".
    unless OpenStudio::EPModel::Construction.method_defined?(:reverseConstruction)
      OpenStudio::EPModel::Construction.define_method(:reverseConstruction) do
        layer_handles = layers.map { |layer| layer.handle.to_s }
        next self if layer_handles == layer_handles.reverse

        reversed = model.getConstructions.find { |candidate| candidate.layers.map { |layer| layer.handle.to_s } == layer_handles.reverse }
        next reversed unless reversed.nil?

        reversed = OpenStudio::EPModel::Construction.new(model)
        reversed.setName("#{nameString} Reversed")
        reversed.setLayers(layers.reverse)
        reversed
      end
    end

    # EPModel's Surface#construction logs a warning whenever the adjacent surface has a different construction, which is
    # expected for interzone pairs (the adjacent surface has the reverse construction); OpenStudio 3.12 doesn't. Read the
    # Construction Name target directly (e.g., for check_surface_assembly_rvalue).
    OpenStudio::EPModel::Surface.define_method(:construction) do
      target = getTarget(iddObject.getFieldIndex('Construction Name').get)
      target.is_initialized ? target.get.to_ConstructionBase : OpenStudio::EPModel::OptionalConstructionBase.new
    end

    # EPModel createAdjacentSurface copies the construction, so both sides of the pair reference the same (possibly
    # non-symmetric) construction and EnergyPlus warns that the layers aren't reversed. OpenStudio 3.12 resets the new
    # surface's construction and its ForwardTranslator then assigns it the original's reverseConstruction; do that here.
    native_create_adjacent_surface = OpenStudio::EPModel::Surface.instance_method(:createAdjacentSurface)
    OpenStudio::EPModel::Surface.define_method(:createAdjacentSurface) do |*args|
      adjacent_surface = native_create_adjacent_surface.bind(self).call(*args)
      next adjacent_surface unless adjacent_surface.is_initialized && construction.is_initialized

      original = construction.get.to_Construction
      adjacent_surface.get.setConstruction(original.get.reverseConstruction) if original.is_initialized
      adjacent_surface
    end

    OpenStudio::EPModel::Space.define_method(:transformation) do
      EPModelCompatibility.space_transformation(self)
    end

    OpenStudio::EPModel::Space.define_method(:setTransformation) do |transformation|
      EPModelCompatibility.set_space_transformation(self, transformation)
      true
    end

    # Keeps building-coordinate geometry unchanged: relative vertices become new_transformation^-1 * old * vertices.
    OpenStudio::EPModel::Space.define_method(:changeTransformation) do |transformation|
      old_transformation = EPModelCompatibility.space_transformation(self)
      return false unless EPModelCompatibility.transform_space_vertices(self, transformation.inverse * old_transformation)

      EPModelCompatibility.set_space_transformation(self, transformation)
      true
    end

    { xOrigin: 0, yOrigin: 1, zOrigin: 2 }.each do |getter, row|
      OpenStudio::EPModel::Space.define_method(getter) do
        EPModelCompatibility.space_transformation(self).matrix[row, 3]
      end

      OpenStudio::EPModel::Space.define_method("set#{getter.to_s[0].upcase}#{getter.to_s[1..]}") do |value|
        matrix = EPModelCompatibility.space_transformation(self).matrix
        new_matrix = OpenStudio::Matrix.new(4, 4, 0)
        (0..3).each { |i| (0..3).each { |j| new_matrix[i, j] = matrix[i, j] } }
        new_matrix[row, 3] = value
        EPModelCompatibility.set_space_transformation(self, OpenStudio::Transformation.new(new_matrix))
        true
      end
    end

    # EPModel defaults new subsurfaces to Window. Like OpenStudio 3.x (SubSurface::defaultSubSurfaceType without a parent
    # surface), default to Skylight for tilts below 60 or at least 179 degrees, otherwise FixedWindow.
    OpenStudio::EPModel::SubSurface.singleton_class.prepend(Module.new do
      def new(*args)
        sub_surface = super
        if (args.size == 2) && args[0].respond_to?(:each) && sub_surface.subSurfaceType.casecmp('Window').zero?
          tilt_deg = sub_surface.tilt * 180.0 / Math::PI
          sub_surface.setSubSurfaceType(((tilt_deg < 60) || (tilt_deg >= 179)) ? 'Skylight' : 'FixedWindow')
        end
        sub_surface
      end
    end)

    # EPModel removes only the object itself; like OpenStudio 3.x, also remove the children: a surface's subsurfaces,
    # and a space's surfaces (with their subsurfaces) and interior partition surfaces.
    native_surface_remove = OpenStudio::EPModel::Surface.instance_method(:remove)
    OpenStudio::EPModel::Surface.define_method(:remove) do
      subSurfaces.each(&:remove)
      native_surface_remove.bind(self).call
    end

    native_space_remove = OpenStudio::EPModel::Space.instance_method(:remove)
    OpenStudio::EPModel::Space.define_method(:remove) do
      EPModelCompatibility.objects_in_space(model.getSurfaces, self).each(&:remove)
      EPModelCompatibility.objects_in_space(model.getInteriorPartitionSurfaces, self).each(&:remove)
      EPModelCompatibility::SpaceTransformations.delete(handle.to_s)
      native_space_remove.bind(self).call
    end

    # EPModel replaces the legacy OpenStudio RoofCeiling surface type with EnergyPlus Roof and Ceiling. Report both as
    # RoofCeiling and store RoofCeiling as Roof; the IDF export derives Roof or Ceiling from the boundary condition.
    native_surface_type = OpenStudio::EPModel::Surface.instance_method(:surfaceType)
    OpenStudio::EPModel::Surface.define_method(:surfaceType) do
      surface_type = native_surface_type.bind(self).call
      ['Roof', 'Ceiling'].include?(surface_type) ? 'RoofCeiling' : surface_type
    end

    native_set_surface_type = OpenStudio::EPModel::Surface.instance_method(:setSurfaceType)
    OpenStudio::EPModel::Surface.define_method(:setSurfaceType) do |surface_type|
      next native_set_surface_type.bind(self).call(surface_type) unless surface_type.to_s.casecmp('RoofCeiling').zero?
      next true if ['Roof', 'Ceiling'].include?(native_surface_type.bind(self).call)

      native_set_surface_type.bind(self).call('Roof') || native_set_surface_type.bind(self).call('Ceiling')
    end

    # EPModel Space has no SpaceType reference, and EPModel SpaceType objects (IDD SpaceList) are not found by
    # Model#getSpaceType, so keep the SpaceType handle as a process-local feature and the objects by handle.
    unless OpenStudio::EPModel::Space.method_defined?(:setSpaceType)
      OpenStudio::EPModel::Space.define_method(:setSpaceType) do |space_type|
        EPModelCompatibility::SpaceTypesByHandle[space_type.handle.to_s] = space_type
        EPModelCompatibility::AdditionalProperties.for_object(self).setFeature('EPModelCompatibility:SpaceTypeHandle', space_type.handle.to_s)
      end
    end

    unless OpenStudio::EPModel::Space.method_defined?(:spaceType)
      OpenStudio::EPModel::Space.define_method(:spaceType) do
        space_type_handle = EPModelCompatibility::AdditionalProperties.for_object(self).getFeatureAsString('EPModelCompatibility:SpaceTypeHandle')
        space_type = space_type_handle.is_initialized ? EPModelCompatibility::SpaceTypesByHandle[space_type_handle.get] : nil
        space_type.nil? ? OpenStudio::EPModel::OptionalSpaceType.new : OpenStudio::EPModel::OptionalSpaceType.new(space_type)
      end
    end

    # Port of OpenStudio 3.x Surface::splitSurfaceForSubSurfaces: splits a wall so that each group of overlapping
    # subsurfaces (expanded to full wall height) is on its own surface. Returns the newly created surfaces.
    unless OpenStudio::EPModel::Surface.method_defined?(:splitSurfaceForSubSurfaces)
      OpenStudio::EPModel::Surface.define_method(:splitSurfaceForSubSurfaces) do
        result = []
        expand = 0.0254
        tol = 0.01 # should be less than expand
        next result unless surfaceType.casecmp('Wall').zero?
        next result if adjacentSurface.is_initialized

        sub_surfaces = subSurfaces.to_a
        next result if sub_surfaces.empty?

        transformation = OpenStudio::Transformation.alignFace(vertices)
        inverse_transformation = transformation.inverse
        face_vertices = (inverse_transformation * vertices).to_a.reverse
        next result if face_vertices.size < 3

        ymin = Float::MAX
        ymax = Float::MIN # matches std::numeric_limits<double>::min()
        face_vertices.each do |face_vertex|
          ymin = [ymin, face_vertex.y].min
          ymax = [ymax, face_vertex.y].max
        end
        next result if ymin > ymax

        masks = []
        handle_to_face_vertices = {}
        sub_surfaces.each do |sub_surface|
          sub_surface_face_vertices = (inverse_transformation * sub_surface.vertices).to_a.reverse
          next if sub_surface_face_vertices.size < 3

          handle_to_face_vertices[sub_surface.handle.to_s] = sub_surface_face_vertices
          xmin = Float::MAX
          xmax = Float::MIN
          sub_surface_face_vertices.each do |face_vertex|
            xmin = [xmin, face_vertex.x].min
            xmax = [xmax, face_vertex.x].max
          end
          next if xmin > xmax

          mask = OpenStudio::Point3dVector.new
          [[xmax + expand, ymax + expand], [xmax + expand, ymin - expand],
           [xmin - expand, ymin - expand], [xmin - expand, ymax + expand]].each { |x, y| mask << OpenStudio::Point3d.new(x, y, 0) }
          masks << mask
        end

        new_faces = [face_vertices]
        OpenStudio.joinAll(masks, tol).each do |mask|
          tmp_faces = []
          new_faces.each do |new_face|
            new_face_vector = OpenStudio::Point3dVector.new
            new_face.each { |point| new_face_vector << point }
            intersection = OpenStudio.intersect(new_face_vector, mask, tol)
            if intersection.is_initialized
              tmp_faces << intersection.get.polygon1.to_a
              intersection.get.newPolygons1.each { |polygon| tmp_faces << polygon.to_a }
            else
              tmp_faces << new_face
            end
          end
          new_faces = tmp_faces
        end

        to_vector = lambda do |points|
          vector = OpenStudio::Point3dVector.new
          points.each { |point| vector << point }
          vector
        end
        new_faces = new_faces.sort_by { |new_face| -OpenStudio.getArea(to_vector.call(new_face)).get }

        new_faces.each_with_index do |new_face, i|
          if i == 0
            surface = self # Re-use the original surface
          else
            surface = model.getSurface(EPModelCompatibility.clone_model_object(self, model).handle).get
            EPModelCompatibility::AdditionalProperties.copy_features(self, surface)
            result << surface
          end
          surface.setVertices(transformation * to_vector.call(new_face.reverse))

          handle_to_face_vertices.each do |sub_surface_handle, sub_surface_face_vertices|
            next unless OpenStudio.pointInPolygon(sub_surface_face_vertices[0], to_vector.call(new_face), tol)

            sub_surface = model.getSubSurface(OpenStudio.toUUID(sub_surface_handle))
            sub_surface.get.setSurface(surface) if sub_surface.is_initialized
          end
        end

        result
      end
    end

    # EPModel SpaceType has no standards space type; keep it as a process-local feature.
    unless OpenStudio::EPModel::SpaceType.method_defined?(:setStandardsSpaceType)
      OpenStudio::EPModel::SpaceType.define_method(:setStandardsSpaceType) do |standards_space_type|
        EPModelCompatibility::AdditionalProperties.for_object(self).setFeature('EPModelCompatibility:StandardsSpaceType', standards_space_type.to_s)
      end
    end

    unless OpenStudio::EPModel::SpaceType.method_defined?(:standardsSpaceType)
      OpenStudio::EPModel::SpaceType.define_method(:standardsSpaceType) do
        EPModelCompatibility::AdditionalProperties.for_object(self).getFeatureAsString('EPModelCompatibility:StandardsSpaceType')
      end
    end

    # EPModel Space inherits IdfObject#clone, which copies only the Space object and does not add it to the model.
    # Like OpenStudio 3.x, clone the space with its surfaces and subsurfaces (adjacent-surface references are not
    # remapped), plus process-local additionalProperties features and the virtual transformation.
    OpenStudio::EPModel::Space.define_method(:clone) do |target_model = model|
      new_space = target_model.getSpace(EPModelCompatibility.clone_model_object(self, target_model).handle).get
      EPModelCompatibility::AdditionalProperties.copy_features(self, new_space)
      EPModelCompatibility.set_space_transformation(new_space, EPModelCompatibility.space_transformation(self))
      surfaces.each do |surface|
        new_surface = target_model.getSurface(EPModelCompatibility.clone_model_object(surface, target_model).handle).get
        raise "Could not assign cloned surface '#{new_surface.name}' to space '#{new_space.name}'." unless new_surface.setSpace(new_space)

        EPModelCompatibility::AdditionalProperties.copy_features(surface, new_surface)
        surface.subSurfaces.each do |sub_surface|
          new_sub_surface = target_model.getSubSurface(EPModelCompatibility.clone_model_object(sub_surface, target_model).handle).get
          raise "Could not assign cloned subsurface '#{new_sub_surface.name}'." unless new_sub_surface.setSurface(new_surface)

          EPModelCompatibility::AdditionalProperties.copy_features(sub_surface, new_sub_surface)
        end
      end
      new_space
    end

    [:intersectSurfaces, :matchSurfaces].each do |function_name|
      native_function = OpenStudio::EPModel.method(function_name)
      OpenStudio::EPModel.define_singleton_method(function_name) do |spaces, *args|
        transformations = spaces.map { |space| [space, EPModelCompatibility.space_transformation(space)] }
        transformations.each { |space, transformation| EPModelCompatibility.transform_space_vertices(space, transformation) }
        result = native_function.call(spaces, *args)
        transformations.each { |space, transformation| EPModelCompatibility.transform_space_vertices(space, transformation.inverse) }
        result
      end
    end

    native_to_idf_file = OpenStudio::EPModel::Model.instance_method(:toIdfFile)
    OpenStudio::EPModel::Model.define_method(:toIdfFile) do |*args|
      EPModelCompatibility.apply_space_transformations(self)
      native_to_idf_file.bind(self).call(*args)
    end

    # Like OpenStudio 3.12, a space's multiplier is its thermal zone's multiplier.
    unless OpenStudio::EPModel::Space.method_defined?(:multiplier)
      OpenStudio::EPModel::Space.define_method(:multiplier) do
        thermal_zone = thermalZone
        thermal_zone.is_initialized ? thermal_zone.get.multiplier : 1
      end
    end

    # Port of OpenStudio 3.12 SubSurface::addOverhang: adds a horizontal overhang above the window in a shading group
    # attached to the window's space, as a Shading:Zone:Detailed object (what the legacy ForwardTranslator writes for
    # space shading) with the window's surface as its base surface.
    unless OpenStudio::EPModel::SubSurface.method_defined?(:addOverhang)
      OpenStudio::EPModel::SubSurface.define_method(:addOverhang) do |depth, offset|
        next EPModelCompatibility::OptionalFacade.new unless ['FixedWindow', 'OperableWindow', 'GlassDoor'].any? { |type| subSurfaceType.casecmp(type).zero? }

        parent_surface = surface
        next EPModelCompatibility::OptionalFacade.new unless parent_surface.is_initialized && parent_surface.get.space.is_initialized

        transformation = OpenStudio::Transformation.alignFace(vertices)
        face_vertices = (transformation.inverse * vertices).to_a
        xmin = face_vertices.map(&:x).min
        xmax = face_vertices.map(&:x).max
        ymax = face_vertices.map(&:y).max
        overhang_vertices = OpenStudio::Point3dVector.new
        [[xmax + offset, ymax + offset, 0], [xmin - offset, ymax + offset, 0],
         [xmin - offset, ymax + offset, depth], [xmax + offset, ymax + offset, depth]].each { |x, y, z| overhang_vertices << OpenStudio::Point3d.new(x, y, z) }

        group = OpenStudio::EPModel::ShadingSurfaceGroup.new(model)
        group.setName("#{nameString} Shading Surfaces")
        EPModelCompatibility::ShadingGroupSpaceHandles[group.id] = parent_surface.get.space.get.handle.to_s
        EPModelCompatibility::ShadingGroupShadedSubSurfaceHandles[group.id] = handle.to_s

        object = model.addObject(OpenStudio::IdfObject.new(OpenStudio::IddObjectType.new('Shading_Zone_Detailed')))
        raise 'Could not add Shading:Zone:Detailed object.' unless object.is_initialized

        shading_surface = EPModelCompatibility::ShadingSurface.new(object.get)
        raise 'Could not set overhang vertices.' unless shading_surface.setVertices(transformation * overhang_vertices)
        raise 'Could not set overhang base surface.' unless EPModelCompatibility.set_pointer(object.get, 'Base Surface Name', parent_surface.get)

        shading_surface.setShadingSurfaceGroup(group)
        EPModelCompatibility::OptionalFacade.new(shading_surface)
      end
    end

    unless OpenStudio::EPModel::SubSurface.method_defined?(:shadingSurfaceGroups)
      OpenStudio::EPModel::SubSurface.define_method(:shadingSurfaceGroups) do
        model.getShadingSurfaceGroups.select { |group| group.shadesSubSurface?(self) }
      end
    end

    OpenStudio::EPModel.const_set(:ShadingSurfaceGroup, Class.new do
      def self.new(model)
        group = EPModelCompatibility::DetailedShadingSurfaceGroup.new(model, OpenStudio.createUUID.to_s)
        group.setName('Shading Surface Group')
        group
      end
    end)

    OpenStudio::EPModel.const_set(:ShadingSurface, Class.new do
      def self.new(vertices, model)
        object = model.addObject(OpenStudio::IdfObject.new(OpenStudio::IddObjectType.new('Shading_Building_Detailed')))
        raise 'Could not add Shading:Building:Detailed object.' unless object.is_initialized

        shading_surface = EPModelCompatibility::ShadingSurface.new(object.get)
        raise 'Could not set shading surface vertices.' unless shading_surface.setVertices(vertices)

        shading_surface
      end
    end)

    unless OpenStudio::EPModel::Model.method_defined?(:getShadingSurfaceGroups)
      OpenStudio::EPModel::Model.define_method(:getShadingSurfaceGroups) do
        group_ids = EPModelCompatibility.detailed_shading_objects(self).filter_map { |object| EPModelCompatibility.shading_group_id(object) }
        group_ids.uniq.map { |group_id| EPModelCompatibility::DetailedShadingSurfaceGroup.new(self, group_id) }
      end
    end

    native_surface_property_convection_coefficients_new = OpenStudio::EPModel::SurfacePropertyConvectionCoefficients.method(:new)
    OpenStudio::EPModel::SurfacePropertyConvectionCoefficients.define_singleton_method(:new) do |model_or_surface|
      if model_or_surface.is_a?(OpenStudio::EPModel::Surface)
        property = native_surface_property_convection_coefficients_new.call(model_or_surface.model)
        unless EPModelCompatibility.set_pointer(property, 'Surface Name', model_or_surface)
          property.remove
          raise 'Unable to associate SurfacePropertyConvectionCoefficients with the Surface.'
        end
        property
      else
        native_surface_property_convection_coefficients_new.call(model_or_surface)
      end
    end

    if OpenStudio::EPModel::SubSurfaceVector.method_defined?(:to_a) && !OpenStudio::EPModel::SubSurfaceVector.method_defined?(:to_ary)
      OpenStudio::EPModel::SubSurfaceVector.define_method(:to_ary) do
        to_a
      end
    end

    # EPModel's PlanarSurface#netArea returns the gross area for surfaces; subtract subsurfaces like OpenStudio 3.x.
    OpenStudio::EPModel::Surface.define_method(:netArea) do
      subSurfaces.inject(grossArea) { |area, sub_surface| area - sub_surface.multiplier * sub_surface.grossArea }
    end

    # Like OpenStudio 3.12, setting an adjacent foundation or other side coefficients also sets the boundary condition.
    # The native setOutsideBoundaryCondition doesn't keep OtherSideCoefficients, so that one writes the field directly.
    { setAdjacentFoundation: 'Foundation', setSurfacePropertyOtherSideCoefficients: 'OtherSideCoefficients' }.each do |method_name, boundary_condition|
      next if OpenStudio::EPModel::Surface.method_defined?(method_name)

      OpenStudio::EPModel::Surface.define_method(method_name) do |object|
        next false unless EPModelCompatibility.set_pointer(self, 'Outside Boundary Condition Object', object)
        next setOutsideBoundaryCondition(boundary_condition) if boundary_condition == 'Foundation'

        setString(iddObject.getFieldIndex('Outside Boundary Condition').get, boundary_condition)
      end
    end

    unless OpenStudio::EPModel::Surface.method_defined?(:adjacentFoundation)
      OpenStudio::EPModel::Surface.define_method(:adjacentFoundation) do
        target = getTarget(iddObject.getFieldIndex('Outside Boundary Condition Object').get)
        foundation = target.is_initialized ? model.getFoundationKivas.find { |kiva| kiva.handle.to_s == target.get.handle.to_s } : nil
        foundation.nil? ? OpenStudio::EPModel::OptionalFoundationKiva.new : OpenStudio::EPModel::OptionalFoundationKiva.new(foundation)
      end
    end

    if not OpenStudio::EPModel::Surface.method_defined?(:createSurfacePropertyExposedFoundationPerimeter)
      OpenStudio::EPModel::Surface.define_method(:createSurfacePropertyExposedFoundationPerimeter) do |calculation_method, exposed_perimeter|
        optional_property = OpenStudio::EPModel::OptionalSurfacePropertyExposedFoundationPerimeter
        existing_property = model.getSurfacePropertyExposedFoundationPerimeters.find do |property|
          target = property.getTarget(property.iddObject.getFieldIndex('Surface Name').get)
          target.is_initialized && target.get.handle.to_s == handle.to_s
        end
        return optional_property.new unless existing_property.nil?

        property = OpenStudio::EPModel::SurfacePropertyExposedFoundationPerimeter.new(model)
        fields_set = EPModelCompatibility.set_pointer(property, 'Surface Name', self)
        fields_set &&= property.setExposedPerimeterCalculationMethod(calculation_method)
        if calculation_method == 'TotalExposedPerimeter'
          fields_set &&= property.setTotalExposedPerimeter(exposed_perimeter)
        elsif calculation_method == 'ExposedPerimeterFraction'
          fields_set &&= property.setExposedPerimeterFraction(exposed_perimeter)
        end

        if not fields_set
          property.remove
          return optional_property.new
        end

        return optional_property.new(property)
      end
    end

    incident_solar_multiplier_class = OpenStudio::EPModel::SurfacePropertyIncidentSolarMultiplier
    unless incident_solar_multiplier_class.method_defined?(:setSubSurface)
      native_constructor = incident_solar_multiplier_class.method(:new)
      incident_solar_multiplier_class.define_singleton_method(:new) do |model_or_subsurface|
        if not model_or_subsurface.is_a?(OpenStudio::EPModel::SubSurface)
          return native_constructor.call(model_or_subsurface)
        end

        subsurface = model_or_subsurface
        subsurface_type = subsurface.subSurfaceType
        unless ['FixedWindow', 'OperableWindow', 'Skylight'].include?(subsurface_type)
          raise ArgumentError, "SurfacePropertyIncidentSolarMultiplier does not support subsurface type '#{subsurface_type}'."
        end

        property = native_constructor.call(subsurface.model)
        if not property.setSubSurface(subsurface)
          property.remove
          raise 'Failed to associate SurfacePropertyIncidentSolarMultiplier with its subsurface.'
        end

        if not property.setIncidentSolarMultiplier(1.0)
          property.remove
          raise 'Failed to set the default incident solar multiplier.'
        end

        return property
      end
    end

    define_pointer_setters(incident_solar_multiplier_class,
                           { setSubSurface: 'Surface Name', setIncidentSolarMultiplierSchedule: 'Incident Solar Multiplier Schedule Name' })
    define_target_getters(incident_solar_multiplier_class,
                          { incidentSolarMultiplierSchedule: ['Incident Solar Multiplier Schedule Name', :to_Schedule, OpenStudio::EPModel::OptionalSchedule] })
    define_pointer_setters(OpenStudio::EPModel::SurfacePropertyOtherSideCoefficients,
                           { setConstantTemperatureSchedule: 'Constant Temperature Schedule Name' })

    # Getters missing from EPModel surface properties. Like OpenStudio 3.12, these return the object (not an optional).
    { [OpenStudio::EPModel::SurfacePropertyIncidentSolarMultiplier, :subSurface] => :to_SubSurface,
      [OpenStudio::EPModel::SurfacePropertyExposedFoundationPerimeter, :surface] => :to_Surface }.each do |(object_class, method_name), cast|
      next if object_class.method_defined?(method_name)

      object_class.define_method(method_name) do
        getTarget(iddObject.getFieldIndex('Surface Name').get).get.send(cast).get
      end
    end

    # Kiva insulation material accessors missing from EPModel.
    [['Interior', 'Horizontal'], ['Interior', 'Vertical'], ['Exterior', 'Horizontal'], ['Exterior', 'Vertical']].each do |side, direction|
      field_name = "#{side} #{direction} Insulation Material Name"
      define_target_getters(OpenStudio::EPModel::FoundationKiva,
                            { "#{side.downcase}#{direction}InsulationMaterial": [field_name, :to_Material, OpenStudio::EPModel::OptionalMaterial] })
      define_pointer_setters(OpenStudio::EPModel::FoundationKiva, { "set#{side}#{direction}InsulationMaterial": field_name })
    end

    unless OpenStudio::EPModel::FoundationKiva.method_defined?(:customBlocks)
      OpenStudio::EPModel::FoundationKiva.define_method(:customBlocks) do
        extensibleGroups.map do |group|
          workspace_group = group.to_WorkspaceExtensibleGroup.get
          EPModelCompatibility::CustomBlock.new(workspace_group.getTarget(0).get.to_Material.get,
                                                group.getDouble(1).get, group.getDouble(2).get, group.getDouble(3).get)
        end
      end
    end

    unless OpenStudio::EPModel::FoundationKiva.method_defined?(:numberofCustomBlocks)
      OpenStudio::EPModel::FoundationKiva.define_method(:numberofCustomBlocks) do
        numExtensibleGroups
      end
    end

    unless OpenStudio::EPModel::FoundationKiva.method_defined?(:addCustomBlock)
      OpenStudio::EPModel::FoundationKiva.define_method(:addCustomBlock) do |material, depth, x_position, z_position|
        numExtensibleGroups < 10 && EPModelCompatibility.push_extensible_group(self, [material.name.to_s, depth, x_position, z_position])
      end
    end

    # --------------------------------------------------------------------------------------------------------------------
    # Internal loads, infiltration, thermal zones, and zone mixing
    # --------------------------------------------------------------------------------------------------------------------

    # EPModel space loads carry their definition fields, so each definition façade creates the load object and delegates
    # the definition setters to it; the <Load>.new(definition) shims below return that object.
    def self.definition_facade(load_class, delegated_methods, &block)
      Class.new do
        extend Forwardable

        attr_reader :equipment

        def_delegators :@equipment, *delegated_methods
        define_method(:initialize) { |model| @equipment = load_class.new(model) }
        class_eval(&block) unless block.nil?
      end
    end

    equipment_definition_methods = [:setName, :setDesignLevel, :setFractionRadiant, :setFractionLatent, :setFractionLost]
    OtherEquipmentDefinition = definition_facade(OpenStudio::EPModel::OtherEquipment, equipment_definition_methods)
    ElectricEquipmentDefinition = definition_facade(OpenStudio::EPModel::ElectricEquipment, equipment_definition_methods)
    LightsDefinition = definition_facade(OpenStudio::EPModel::Lights,
                                         [:setName, :setLightingLevel, :setFractionRadiant, :setFractionVisible, :setReturnAirFraction])
    WaterUseEquipmentDefinition = definition_facade(OpenStudio::EPModel::WaterUseEquipment, [:setName, :setPeakFlowRate, :setEndUseSubcategory]) do
      def setTargetTemperatureSchedule(schedule)
        EPModelCompatibility.set_pointer(@equipment, 'Target Temperature Schedule Name', schedule)
      end
    end
    PeopleDefinition = definition_facade(OpenStudio::EPModel::People, [:setName]) do
      { setNumberofPeople: 'Number of People', setFractionRadiant: 'Fraction Radiant',
        setSensibleHeatFraction: 'Sensible Heat Fraction', setCarbonDioxideGenerationRate: 'Carbon Dioxide Generation Rate' }.each do |method_name, field_name|
        define_method(method_name) { |value| @equipment.setDouble(@equipment.iddObject.getFieldIndex(field_name).get, value) }
      end

      # Maps the legacy OpenStudio ZoneAveraged value to its EnergyPlus equivalent, EnclosureAveraged.
      def setMeanRadiantTemperatureCalculationType(value)
        value = 'EnclosureAveraged' if value.to_s == 'ZoneAveraged'
        @equipment.setString(@equipment.iddObject.getFieldIndex('Mean Radiant Temperature Calculation Type').get, value)
      end

      def setEnableASHRAE55ComfortWarnings(value)
        @equipment.setString(@equipment.iddObject.getFieldIndex('Enable ASHRAE 55 Comfort Warnings').get, value ? 'Yes' : 'No')
      end
    end
    expose_classes(:OtherEquipmentDefinition, :ElectricEquipmentDefinition, :LightsDefinition, :WaterUseEquipmentDefinition, :PeopleDefinition)

    load_definition_classes = { OpenStudio::EPModel::OtherEquipment => OtherEquipmentDefinition,
                                OpenStudio::EPModel::ElectricEquipment => ElectricEquipmentDefinition,
                                OpenStudio::EPModel::Lights => LightsDefinition,
                                OpenStudio::EPModel::WaterUseEquipment => WaterUseEquipmentDefinition,
                                OpenStudio::EPModel::People => PeopleDefinition }
    load_definition_classes.each do |load_class, definition_class|
      native_new = load_class.method(:new)
      load_class.define_singleton_method(:new) do |model_or_definition|
        model_or_definition.is_a?(definition_class) ? model_or_definition.equipment : native_new.call(model_or_definition)
      end

      # Like OpenStudio 3.12, <load>.<load>Definition and #definition return the object carrying the definition fields.
      definition_getter = definition_class.name.split('::').last.sub(/\A./, &:downcase)
      [definition_getter, 'definition'].each do |method_name|
        next if load_class.method_defined?(method_name)

        load_class.define_method(method_name) { self }
      end

      # EnergyPlus space loads have no multiplier field (HPXML only sets zone multipliers); report 3.12's default of 1.
      load_class.define_method(:multiplier) { 1.0 } unless load_class.method_defined?(:multiplier)
    end

    # Casting the "definition" (the equipment object itself) back to its definition type, e.g.
    # oe.definition.to_OtherEquipmentDefinition.get; the inherited SWIG casts call module functions EPModel lacks.
    [OpenStudio::EPModel::OtherEquipment, OpenStudio::EPModel::ElectricEquipment].each do |load_class|
      load_class.define_method("to_#{load_definition_classes[load_class].name.split('::').last}") do
        EPModelCompatibility::OptionalFacade.new(self)
      end
    end

    # EPModel equipment objects carry the definition fields, so return them as the definitions.
    { getElectricEquipmentDefinitions: :getElectricEquipments, getOtherEquipmentDefinitions: :getOtherEquipments }.each do |definitions_getter, equipment_getter|
      next if OpenStudio::EPModel::Model.method_defined?(definitions_getter)

      OpenStudio::EPModel::Model.define_method(definitions_getter) { send(equipment_getter) }
    end

    # Space and schedule accessors missing from EPModel space loads and infiltration. Like OpenStudio 3.12's schedule type
    # registry, the setters supply legacy type limits to schedules without them (e.g., detailed ScheduleFile schedules).
    space_field = 'Zone or ZoneList or Space or SpaceList Name'
    { OpenStudio::EPModel::OtherEquipment => { setSpace: space_field, setSchedule: 'Schedule Name' },
      OpenStudio::EPModel::ElectricEquipment => { setSpace: space_field, setSchedule: ['Schedule Name', 'Fractional'] },
      OpenStudio::EPModel::Lights => { setSpace: space_field, setSchedule: ['Schedule Name', 'Fractional'] },
      OpenStudio::EPModel::People => { setSpace: space_field, setNumberofPeopleSchedule: ['Number of People Schedule Name', 'Fractional'],
                                       setActivityLevelSchedule: ['Activity Level Schedule Name', 'ActivityLevel'] },
      OpenStudio::EPModel::WaterUseEquipment => { setFlowRateFractionSchedule: 'Flow Rate Fraction Schedule Name' },
      OpenStudio::EPModel::SpaceInfiltrationDesignFlowRate => { setSpace: space_field, setSchedule: 'Schedule Name' },
      OpenStudio::EPModel::SpaceInfiltrationEffectiveLeakageArea => { setSpace: 'Zone or Space Name', setSchedule: 'Schedule Name' } }.each do |load_class, setters|
      define_pointer_setters(load_class, setters)
    end

    optional_space = [space_field, :to_Space, OpenStudio::EPModel::OptionalSpace]
    schedule_getter = ->(field_name) { [field_name, :to_Schedule, OpenStudio::EPModel::OptionalSchedule] }
    { OpenStudio::EPModel::OtherEquipment => { space: optional_space, schedule: schedule_getter.call('Schedule Name') },
      OpenStudio::EPModel::ElectricEquipment => { space: optional_space, schedule: schedule_getter.call('Schedule Name') },
      OpenStudio::EPModel::Lights => { space: optional_space, schedule: schedule_getter.call('Schedule Name') },
      OpenStudio::EPModel::People => { space: optional_space, numberofPeopleSchedule: schedule_getter.call('Number of People Schedule Name'),
                                       activityLevelSchedule: schedule_getter.call('Activity Level Schedule Name') },
      OpenStudio::EPModel::WaterUseEquipment => { flowRateFractionSchedule: schedule_getter.call('Flow Rate Fraction Schedule Name'),
                                                  targetTemperatureSchedule: schedule_getter.call('Target Temperature Schedule Name') },
      OpenStudio::EPModel::SpaceInfiltrationDesignFlowRate => { space: optional_space } }.each do |load_class, getters|
      define_target_getters(load_class, getters)
    end

    # EPModel People has Number of People and Sensible Heat Fraction fields but no getters (empty when autocalculated).
    { numberOfPeople: 'Number of People', numberofPeople: 'Number of People',
      sensibleHeatFraction: 'Sensible Heat Fraction' }.each do |method_name, field_name|
      next if OpenStudio::EPModel::People.method_defined?(method_name)

      OpenStudio::EPModel::People.define_method(method_name) do
        value = getDouble(iddObject.getFieldIndex(field_name).get)
        value.is_initialized ? OpenStudio::OptionalDouble.new(value.get) : OpenStudio::OptionalDouble.new
      end
    end

    # Sequential fraction schedule accessors, delegated to the zone's ZoneHVAC:EquipmentList.
    ['Heating', 'Cooling'].each do |mode|
      getter = :"sequential#{mode}FractionSchedule"
      setter = :"setSequential#{mode}FractionSchedule"
      unless OpenStudio::EPModel::ThermalZone.method_defined?(setter)
        OpenStudio::EPModel::ThermalZone.define_method(setter) do |equipment, schedule|
          equipment_list = EPModelCompatibility.zone_equipment_list(self)
          !equipment_list.nil? && equipment_list.send(setter, equipment, schedule)
        end
      end
      next if OpenStudio::EPModel::ThermalZone.method_defined?(getter)

      OpenStudio::EPModel::ThermalZone.define_method(getter) do |equipment|
        equipment_list = EPModelCompatibility.zone_equipment_list(self)
        equipment_list.nil? ? OpenStudio::EPModel::OptionalSchedule.new : equipment_list.send(getter, equipment)
      end
    end

    unless OpenStudio::EPModel::ThermalZone.method_defined?(:spaces)
      OpenStudio::EPModel::ThermalZone.define_method(:spaces) do
        model.getSpaces.select do |space|
          zone = space.thermalZone
          zone.is_initialized && zone.get.handle.to_s == handle.to_s
        end
      end
    end

    unless OpenStudio::EPModel::ThermalZone.method_defined?(:floorArea)
      OpenStudio::EPModel::ThermalZone.define_method(:floorArea) do
        spaces.sum(&:floorArea)
      end
    end

    unless OpenStudio::EPModel::ThermalZone.method_defined?(:isPlenum)
      OpenStudio::EPModel::ThermalZone.define_method(:isPlenum) do
        (model.getAirLoopHVACReturnPlenums.to_a + model.getAirLoopHVACSupplyPlenums.to_a).any? do |plenum|
          zone = plenum.thermalZone
          zone.is_initialized && zone.get.handle.to_s == handle.to_s
        end
      end
    end

    # Like OpenStudio 3.x, return ZoneMixing objects that use this zone as either the receiving or source zone.
    unless OpenStudio::EPModel::ThermalZone.method_defined?(:zoneMixing)
      OpenStudio::EPModel::ThermalZone.define_method(:zoneMixing) do
        model.getZoneMixings.select do |zone_mixing|
          ['Zone or Space Name', 'Source Zone or Space Name'].any? do |field_name|
            target = zone_mixing.getTarget(zone_mixing.iddObject.getFieldIndex(field_name).get)
            target.is_initialized && target.get.handle.to_s == handle.to_s
          end
        end
      end
    end

    # EPModel's constructor takes only a model; like OpenStudio 3.12's ZoneMixing.new(zone), set the receiving zone.
    native_zone_mixing_new = OpenStudio::EPModel::ZoneMixing.method(:new)
    OpenStudio::EPModel::ZoneMixing.define_singleton_method(:new) do |model_or_zone|
      next native_zone_mixing_new.call(model_or_zone) if model_or_zone.is_a?(OpenStudio::EPModel::Model)

      zone_mixing = native_zone_mixing_new.call(model_or_zone.model)
      unless EPModelCompatibility.set_pointer(zone_mixing, 'Zone or Space Name', model_or_zone)
        zone_mixing.remove
        raise 'Unable to associate ZoneMixing with the destination zone or space.'
      end
      zone_mixing
    end

    define_pointer_setters(OpenStudio::EPModel::ZoneMixing, { setSourceZone: 'Source Zone or Space Name' })

    # --------------------------------------------------------------------------------------------------------------------
    # Schedules, calendar, site, and workflow
    # --------------------------------------------------------------------------------------------------------------------

    # EPModel has no YearDescription; the calendar year is the RunPeriod Begin Year (see Location.apply_year). The
    # façade supports OpenStudio 3.12 callers such as model.getYearDescription.assumedYear (2009 when no year is set).
    class YearDescription
      def initialize(model)
        @run_period = model.getRunPeriod
        @begin_year_index = @run_period.iddObject.getFieldIndex('Begin Year').get
      end

      def calendarYear
        year = @run_period.getInt(@begin_year_index)
        year.is_initialized ? OpenStudio::OptionalInt.new(year.get) : OpenStudio::OptionalInt.new
      end

      def assumedYear
        year = calendarYear
        year.is_initialized ? year.get : 2009
      end

      def setCalendarYear(year)
        @run_period.setInt(@begin_year_index, year)
      end
    end

    unless OpenStudio::EPModel::Model.method_defined?(:alwaysOffDiscreteSchedule)
      OpenStudio::EPModel::Model.define_method(:alwaysOffDiscreteSchedule) do
        schedule = getScheduleConstantByName('Always Off Discrete')
        if schedule.is_initialized
          raise 'Always Off Discrete schedule must have a value of zero.' unless schedule.get.value == 0.0

          limits = schedule.get.scheduleTypeLimits
          unless limits.is_initialized && limits.get.numericType.is_initialized && limits.get.numericType.get.casecmp('Discrete').zero?
            raise 'Always Off Discrete schedule must have discrete type limits.'
          end

          return schedule.get
        end

        schedule = OpenStudio::EPModel::ScheduleConstant.new(self)
        raise 'Could not name Always Off Discrete schedule.' unless schedule.setName('Always Off Discrete')
        raise 'Could not set Always Off Discrete schedule value.' unless schedule.setValue(0.0)

        limits = alwaysOnDiscreteSchedule.scheduleTypeLimits
        raise 'Could not find discrete schedule type limits.' unless limits.is_initialized
        raise 'Could not set Always Off Discrete schedule type limits.' unless schedule.setScheduleTypeLimits(limits.get)

        return schedule
      end
    end

    native_ruleset_set_schedule_type_limits = OpenStudio::EPModel::ScheduleRuleset.instance_method(:setScheduleTypeLimits)
    OpenStudio::EPModel::ScheduleRuleset.define_method(:setScheduleTypeLimits) do |limits|
      return false unless native_ruleset_set_schedule_type_limits.bind(self).call(limits)

      days = [defaultDaySchedule, summerDesignDaySchedule, winterDesignDaySchedule, holidaySchedule, customDay1Schedule, customDay2Schedule]
      days.concat(scheduleRules.map(&:daySchedule))
      days.uniq { |day| day.handle.to_s }.each do |day|
        raise "Could not set schedule type limits on '#{day.name}'." unless day.setScheduleTypeLimits(limits)
      end
      true
    end

    native_schedule_rule_new = OpenStudio::EPModel::ScheduleRule.method(:new)
    OpenStudio::EPModel::ScheduleRule.define_singleton_method(:new) do |*args|
      rule = native_schedule_rule_new.call(*args)
      limits = args[0].scheduleTypeLimits
      if limits.is_initialized && !rule.daySchedule.setScheduleTypeLimits(limits.get)
        raise "Could not set schedule type limits on '#{rule.daySchedule.name}'."
      end

      rule
    end

    # EPModel returns a ScheduleRuleVector; OpenStudio 3.12 returns an Array (e.g., callers subtract rule lists).
    native_schedule_rules = OpenStudio::EPModel::ScheduleRuleset.instance_method(:scheduleRules)
    OpenStudio::EPModel::ScheduleRuleset.define_method(:scheduleRules) do
      native_schedule_rules.bind(self).call.to_a
    end

    [:setHeatingSetpointTemperatureSchedule, :setCoolingSetpointTemperatureSchedule].each do |method_name|
      native_setter = OpenStudio::EPModel::ThermostatSetpointDualSetpoint.instance_method(method_name)
      OpenStudio::EPModel::ThermostatSetpointDualSetpoint.define_method(method_name) do |schedule|
        return false unless native_setter.bind(self).call(schedule)

        ruleset = schedule.to_ScheduleRuleset
        if ruleset.is_initialized
          limits = ruleset.get.scheduleTypeLimits
          if limits.is_initialized && !ruleset.get.setScheduleTypeLimits(limits.get)
            raise "Could not set schedule type limits on '#{schedule.name}'."
          end
        end
        true
      end
    end

    unless OpenStudio::EPModel::Model.method_defined?(:getYearDescription)
      OpenStudio::EPModel::Model.define_method(:getYearDescription) do
        EPModelCompatibility::YearDescription.new(self)
      end
    end

    unless OpenStudio::EPModel::Model.method_defined?(:yearDescription)
      OpenStudio::EPModel::Model.define_method(:yearDescription) do
        EPModelCompatibility::OptionalFacade.new(EPModelCompatibility::YearDescription.new(self))
      end
    end

    # EPModel ScheduleRule stores only month/day and returns dates in 2009; 3.12 returns them in the model's calendar year.
    [:startDate, :endDate].each do |method_name|
      native_rule_date = OpenStudio::EPModel::ScheduleRule.instance_method(method_name)
      OpenStudio::EPModel::ScheduleRule.define_method(method_name) do
        date = native_rule_date.bind(self).call
        next date unless date.is_initialized

        OpenStudio::OptionalDate.new(OpenStudio::Date.new(date.get.monthOfYear, date.get.dayOfMonth, model.getYearDescription.assumedYear))
      end
    end

    # EPModel returns the raw DST date field (e.g., "Mar 12" or "3/12"); 3.12 returns an OpenStudio::Date.
    [:startDate, :endDate].each do |method_name|
      native_dst_date = OpenStudio::EPModel::RunPeriodControlDaylightSavingTime.instance_method(method_name)
      OpenStudio::EPModel::RunPeriodControlDaylightSavingTime.define_method(method_name) do
        value = native_dst_date.bind(self).call
        next value unless value.is_a?(String)

        if (match = value.strip.match(%r{\A(\d{1,2})/(\d{1,2})\z}))
          month, day = match[1].to_i, match[2].to_i
        elsif (match = value.strip.match(/\A([A-Za-z]{3})[a-z]*\s+(\d{1,2})\z/))
          month, day = Date::ABBR_MONTHNAMES.index(match[1].capitalize), match[2].to_i
        else
          raise "Unsupported daylight saving date '#{value}' on '#{name}'."
        end
        OpenStudio::Date.new(OpenStudio::MonthOfYear.new(month), day, model.getYearDescription.assumedYear)
      end
    end

    # EPModel has no interval schedules; HPXML detailed schedules use ScheduleFile.
    unless OpenStudio::EPModel::Model.method_defined?(:getScheduleFixedIntervals)
      OpenStudio::EPModel::Model.define_method(:getScheduleFixedIntervals) do
        []
      end
    end

    # EPModel's ScheduleFile constructor requires a path it can find directly. Like OpenStudio 3.x, resolve a relative
    # file name against the model's (native) workflowJSON file paths first, then restore the relative name so the IDF
    # references it relative to the run directory.
    OpenStudio::EPModel::ScheduleFile.singleton_class.prepend(Module.new do
      def new(model, file_path, *args)
        relative_path = nil
        if (not File.absolute_path?(file_path.to_s)) && model.respond_to?(:workflowJSON)
          found_path = model.workflowJSON.findFile(file_path.to_s)
          if found_path.is_initialized
            relative_path = file_path.to_s
            file_path = found_path.get.to_s
          end
        end
        schedule_file = super(model, file_path, *args)
        if (not relative_path.nil?) && (not schedule_file.setFileName(relative_path))
          raise "Could not set relative file name '#{relative_path}' on ScheduleFile."
        end

        schedule_file
      end
    end)

    { OpenStudio::EPModel::SiteGroundTemperatureShallow => 'SurfaceGroundTemperature',
      OpenStudio::EPModel::SiteGroundTemperatureDeep => 'DeepGroundTemperature' }.each do |ground_temperature_class, field_suffix|
      if not ground_temperature_class.method_defined?(:resetAllMonths)
        ground_temperature_class.define_method(:resetAllMonths) do
          Date::MONTHNAMES[1..12].each do |month|
            public_send("reset#{month}#{field_suffix}")
          end
          nil
        end
      end

      next unless not ground_temperature_class.method_defined?(:setAllMonthlyTemperatures)

      ground_temperature_class.define_method(:setAllMonthlyTemperatures) do |temperatures|
        if temperatures.size != 12
          return false
        end

        Date::MONTHNAMES[1..12].each_with_index do |month, index|
          public_send("set#{month}#{field_suffix}", temperatures[index])
        end
        true
      end
    end

    # The OpenStudio 4.0 workflow resolves the weather file only at initialization (OSW weather_file or seed model) and
    # runs EnergyPlus on <run dir>/in.epw; unlike OpenStudio 3.x, it doesn't pick up a weather file set by a model measure.
    # When running under an OSW, also stage the EPW there.
    native_set_last_epw_file_path = OpenStudio::Measure::OSRunner.instance_method(:setLastEpwFilePath)
    OpenStudio::Measure::OSRunner.define_method(:setLastEpwFilePath) do |epw_path|
      native_set_last_epw_file_path.bind(self).call(epw_path)
      next unless workflow.oswPath.is_initialized

      run_dir = workflow.absoluteRunDir.to_s
      FileUtils.mkdir_p(run_dir)
      FileUtils.cp(epw_path.to_s, File.join(run_dir, 'in.epw'))
    end

    # --------------------------------------------------------------------------------------------------------------------
    # HVAC
    # --------------------------------------------------------------------------------------------------------------------

    # EPModel declares the fan coil's OutdoorAir:Mixer OA node in an OutdoorAir:NodeList, whose entries are plain
    # node name strings, so renaming the node (e.g., in prefix_object_names) breaks the declaration. Record the
    # node handle for each matching entry so the addObjects shim can refresh the name later.
    def self.record_outdoor_air_node_list_entries(fan_coil)
      mixer_index = fan_coil.iddObject.getFieldIndex('Outdoor Air Mixer Name')
      return unless mixer_index.is_initialized

      mixer = fan_coil.getTarget(mixer_index.get)
      return unless mixer.is_initialized

      oa_node_index = mixer.get.iddObject.getFieldIndex('Outdoor Air Stream Node Name')
      return unless oa_node_index.is_initialized

      oa_node = mixer.get.getTarget(oa_node_index.get)
      return unless oa_node.is_initialized

      record_outdoor_air_node_list_node(fan_coil.model, oa_node.get)
    end

    # Records the node handle for each OutdoorAir:NodeList entry that names the node (also used for the
    # AirLoopHVACOutdoorAirSystem outboard OA node, which EPModel declares the same way).
    def self.record_outdoor_air_node_list_node(model, oa_node)
      model.getObjectsByType(OpenStudio::IddObjectType.new('OutdoorAir:NodeList')).each do |node_list|
        node_list.extensibleGroups.each_with_index do |group, i|
          next unless group.getString(0).to_s.casecmp?(oa_node.nameString)

          (OutdoorAirNodeListNodeHandles[node_list.handle.to_s] ||= {})[i] = oa_node.handle.to_s
        end
      end
    end

    # EPModel lacks the DX multi-speed StageData classes; these façades collect the OpenStudio 3.12 setter calls for the
    # addStage shims, which write them to the coil's extensible groups, and serve the getters used by the EMS programs.
    class MultiSpeedCoilStageData
      # Defines setters that store the value (method name => instance variable).
      def self.stage_setters(setters)
        setters.each { |method_name, variable| define_method(method_name) { |value| instance_variable_set(variable, value) } }
      end

      # Defines getters for the curves by constructor position (nil skips a position).
      def self.curve_getters(*method_names)
        method_names.each_with_index { |method_name, index| define_method(method_name) { @curves[index] } unless method_name.nil? }
      end

      stage_setters({ setRatedAirFlowRate: :@airflow, setRatedWasteHeatFractionofPowerInput: :@waste_heat_fraction })

      # Curve order matches the OpenStudio 3.12 constructor: capacity f(T), capacity f(flow fraction), EIR f(T),
      # EIR f(flow fraction), part load fraction correlation, and waste heat f(T).
      curve_getters(nil, nil, :energyInputRatioFunctionofTemperatureCurve, :energyInputRatioFunctionofFlowFractionCurve,
                    :partLoadFractionCorrelationCurve)

      attr_reader :curve_names

      def initialize(_model, *curves)
        raise 'Expected 6 performance curves for multi-speed coil stage.' unless curves.size == 6

        @curves = curves
        @curve_names = curves.map { |curve| curve.name.to_s }
      end

      def ratedAirFlowRate
        OpenStudio::OptionalDouble.new(@airflow)
      end
    end

    class CoilCoolingDXMultiSpeedStageData < MultiSpeedCoilStageData
      stage_setters({ setGrossRatedTotalCoolingCapacity: :@capacity, setGrossRatedCoolingCOP: :@cop,
                      setGrossRatedSensibleHeatRatio: :@sensible_heat_ratio, setNominalTimeforCondensateRemovaltoBegin: :@condensate_removal_time,
                      setRatioofInitialMoistureEvaporationRateandSteadyStateLatentCapacity: :@initial_moisture_evaporation_ratio,
                      setMaximumCyclingRate: :@maximum_cycling_rate, setLatentCapacityTimeConstant: :@latent_capacity_time_constant })
      curve_getters(:totalCoolingCapacityFunctionofTemperatureCurve, :totalCoolingCapacityFunctionofFlowFractionCurve)

      def grossRatedTotalCoolingCapacity
        OpenStudio::OptionalDouble.new(@capacity)
      end

      def grossRatedCoolingCOP
        @cop
      end

      def grossRatedSensibleHeatRatio
        @sensible_heat_ratio.nil? ? OpenStudio::OptionalDouble.new : OpenStudio::OptionalDouble.new(@sensible_heat_ratio)
      end

      def idf_fields
        [@capacity, @sensible_heat_ratio, @cop, @airflow, 773.3, 934.4] + curve_names[0, 5] +
          [@condensate_removal_time, @initial_moisture_evaporation_ratio, @maximum_cycling_rate, @latent_capacity_time_constant,
           @waste_heat_fraction, curve_names[5], 0.9, 'Autosize', 'Autosize']
      end
    end

    class CoilHeatingDXMultiSpeedStageData < MultiSpeedCoilStageData
      stage_setters({ setGrossRatedHeatingCapacity: :@capacity, setGrossRatedHeatingCOP: :@cop })
      curve_getters(:heatingCapacityFunctionofTemperatureCurve, :heatingCapacityFunctionofFlowFractionCurve)

      def grossRatedHeatingCapacity
        OpenStudio::OptionalDouble.new(@capacity)
      end

      def grossRatedHeatingCOP
        @cop
      end

      def idf_fields
        [@capacity, @cop, @airflow, 773.3, 934.4] + curve_names[0, 5] + [@waste_heat_fraction, curve_names[5]]
      end
    end

    class WaterToAirHeatPumpSpeed
      def initialize(group, fields, mode)
        @group = group.to_WorkspaceExtensibleGroup.get
        @fields = fields
        @capacity_curve_field = "Speed Total #{mode} Capacity Function of Air Flow Fraction Curve Name"
      end

      def totalHeatingCapacityFunctionofAirFlowFractionCurve
        @group.getTarget(@fields.fetch(@capacity_curve_field)).get
      end
      alias totalCoolingCapacityFunctionofAirFlowFractionCurve totalHeatingCapacityFunctionofAirFlowFractionCurve

      def energyInputRatioFunctionofAirFlowFractionCurve
        @group.getTarget(@fields.fetch('Speed Energy Input Ratio Function of Air Flow Fraction Curve Name')).get
      end

      { referenceUnitRatedWaterFlowRate: 'Speed Reference Unit Rated Water Flow Rate',
        referenceUnitRatedAirFlowRate: 'Speed Reference Unit Rated Air Flow Rate',
        referenceUnitGrossRatedTotalCoolingCapacity: 'Speed Reference Unit Gross Rated Total Cooling Capacity',
        referenceUnitGrossRatedCoolingCOP: 'Speed Reference Unit Gross Rated Cooling COP',
        referenceUnitGrossRatedHeatingCapacity: 'Speed Reference Unit Gross Rated Heating Capacity',
        referenceUnitGrossRatedHeatingCOP: 'Speed Reference Unit Gross Rated Heating COP' }.each do |method_name, field_name|
        define_method(method_name) { @group.getDouble(@fields.fetch(field_name)).get }
      end
      alias referenceUnitRatedAirFlow referenceUnitRatedAirFlowRate
    end

    class SupplyAirflowRatioField
      attr_reader :heating_ratio, :cooling_ratio

      def initialize(heating_ratio = nil, cooling_ratio = nil)
        @heating_ratio = heating_ratio
        @cooling_ratio = cooling_ratio
      end

      def self.fromCoolingRatio(cooling_ratio)
        new(nil, cooling_ratio)
      end

      def heatingRatio
        @heating_ratio.nil? ? OpenStudio::OptionalDouble.new : OpenStudio::OptionalDouble.new(@heating_ratio)
      end

      def coolingRatio
        @cooling_ratio.nil? ? OpenStudio::OptionalDouble.new : OpenStudio::OptionalDouble.new(@cooling_ratio)
      end
    end

    class UnitarySystemPerformanceMultispeed
      attr_reader :model, :supply_airflow_ratio_fields, :single_mode_operation
      alias supplyAirflowRatioFields supply_airflow_ratio_fields

      def initialize(model)
        @model = model
        @supply_airflow_ratio_fields = []
        @single_mode_operation = false
      end

      def setSingleModeOperation(single_mode_operation)
        @single_mode_operation = single_mode_operation
        true
      end

      def addSupplyAirflowRatioField(ratio_field)
        raise 'Expected SupplyAirflowRatioField.' unless ratio_field.is_a?(SupplyAirflowRatioField)

        @supply_airflow_ratio_fields << ratio_field
        true
      end

      def to_UnitarySystemPerformanceMultispeed
        OptionalFacade.new(self)
      end

      # Rebuilds the facade from a UnitarySystemPerformance:Multispeed workspace object.
      def self.from_workspace_object(model, object)
        performance = new(model)
        object.extensibleGroups.each do |group|
          ratios = [0, 1].map { |index| group.getDouble(index).is_initialized ? group.getDouble(index).get : nil }
          performance.addSupplyAirflowRatioField(SupplyAirflowRatioField.new(*ratios))
        end
        performance
      end
    end

    def self.add_unitary_system_performance_multispeed(unitary, performance)
      ratio_fields = performance.supply_airflow_ratio_fields
      raise "Unitary system '#{unitary.name}' has no supply airflow ratios." if ratio_fields.empty?

      heating_speed_count = [ratio_fields.count { |ratio_field| !ratio_field.heating_ratio.nil? }, 1].max
      cooling_speed_count = [ratio_fields.count { |ratio_field| !ratio_field.cooling_ratio.nil? }, 1].max

      performance_object = OpenStudio::IdfObject.new(OpenStudio::IddObjectType.new('UnitarySystemPerformance_Multispeed'))
      performance_name = "#{unitary.name} Unitary System Performance"
      unless performance_object.setName(performance_name).is_initialized
        raise "Could not name UnitarySystemPerformance:Multispeed for '#{unitary.name}'."
      end

      fields = {
        'Number of Speeds for Heating' => heating_speed_count,
        'Number of Speeds for Cooling' => cooling_speed_count,
        'Single Mode Operation' => performance.single_mode_operation ? 'Yes' : 'No',
        'No Load Supply Air Flow Rate Ratio' => 1.0
      }
      fields.each do |field_name, value|
        field_index = performance_object.iddObject.getFieldIndex(field_name)
        raise "Could not find '#{field_name}' field for '#{performance_name}'." unless field_index.is_initialized

        if value.is_a?(Integer)
          field_set = performance_object.setInt(field_index.get, value)
        elsif value.is_a?(Numeric)
          field_set = performance_object.setDouble(field_index.get, value)
        else
          field_set = performance_object.setString(field_index.get, value)
        end
        raise "Could not set '#{field_name}' for '#{performance_name}'." unless field_set
      end

      ratio_fields.each do |ratio_field|
        ratios = [ratio_field.heating_ratio || 'Autosize', ratio_field.cooling_ratio || 'Autosize']
        raise "Could not set supply airflow ratios for '#{performance_name}'." unless push_extensible_group(performance_object, ratios)
      end

      performance_object = performance.model.addObject(performance_object)
      raise "Could not add '#{performance_name}' to the model." unless performance_object.is_initialized

      type_field = unitary.iddObject.getFieldIndex('Design Specification Multispeed Object Type').get
      unless unitary.setString(type_field, 'UnitarySystemPerformance:Multispeed') &&
             set_pointer(unitary, 'Design Specification Multispeed Object Name', performance_object.get)
        raise "Could not set the design specification multispeed object for '#{unitary.name}'."
      end
    end

    expose_classes(:CoilCoolingDXMultiSpeedStageData, :CoilHeatingDXMultiSpeedStageData, :SupplyAirflowRatioField, :UnitarySystemPerformanceMultispeed)

    # addStage writes the stage fields to an extensible group and updates Number of Speeds once the second stage is added
    # (the IDD minimum); stages returns the recorded façades (process-local; see MultiSpeedCoilStages).
    { OpenStudio::EPModel::CoilCoolingDXMultiSpeed => CoilCoolingDXMultiSpeedStageData,
      OpenStudio::EPModel::CoilHeatingDXMultiSpeed => CoilHeatingDXMultiSpeedStageData }.each do |coil_class, stage_class|
      unless coil_class.method_defined?(:addStage)
        coil_class.define_method(:addStage) do |stage|
          raise "Expected #{stage_class.name.split('::').last} for coil '#{name}'." unless stage.is_a?(stage_class)
          raise "Could not add a stage to coil '#{name}'." unless EPModelCompatibility.push_extensible_group(self, stage.idf_fields)

          number_of_speeds = numExtensibleGroups
          if number_of_speeds > 1 && !setInt(iddObject.getFieldIndex('Number of Speeds').get, number_of_speeds)
            raise "Could not set Number of Speeds for coil '#{name}'."
          end

          (EPModelCompatibility::MultiSpeedCoilStages[handle.to_s] ||= []) << stage
        end
      end
      next if coil_class.method_defined?(:stages)

      coil_class.define_method(:stages) do
        EPModelCompatibility::MultiSpeedCoilStages.fetch(handle.to_s, []).dup
      end
    end

    unless OpenStudio::EPModel::AirLoopHVACUnitarySystem.method_defined?(:setDesignSpecificationMultispeedObject)
      OpenStudio::EPModel::AirLoopHVACUnitarySystem.define_method(:setDesignSpecificationMultispeedObject) do |performance|
        raise 'Expected UnitarySystemPerformanceMultispeed.' unless performance.is_a?(EPModelCompatibility::UnitarySystemPerformanceMultispeed)

        EPModelCompatibility.add_unitary_system_performance_multispeed(self, performance)
        true
      end
    end

    # EPModel CoilHeatingElectricMultiStage stores stages as (Stage Efficiency, Stage Nominal Capacity) extensible groups
    # and has no stage data class or addStage/stages. Like OpenStudio 3.12, nominalCapacity returns an optional double
    # and efficiency a Float.
    class CoilHeatingElectricMultiStageStageData
      attr_reader :efficiency

      def initialize(_model = nil, efficiency: 1.0, nominal_capacity: nil)
        @efficiency = efficiency
        @nominal_capacity = nominal_capacity
      end

      def setEfficiency(efficiency)
        @efficiency = efficiency
        true
      end

      def setNominalCapacity(nominal_capacity)
        @nominal_capacity = nominal_capacity
        true
      end

      def nominalCapacity
        @nominal_capacity.nil? ? OpenStudio::OptionalDouble.new : OpenStudio::OptionalDouble.new(@nominal_capacity)
      end
    end

    class AirTerminalSingleDuctUncontrolled
      def self.new(model, schedule)
        OpenStudio::EPModel::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, schedule)
      end
    end

    native_zone_hvac_four_pipe_fan_coil_new = OpenStudio::EPModel::ZoneHVACFourPipeFanCoil.method(:new)
    OpenStudio::EPModel::ZoneHVACFourPipeFanCoil.define_singleton_method(:new) do |*args|
      if args.length != 5
        return native_zone_hvac_four_pipe_fan_coil_new.call(*args)
      end

      model, availability_schedule, fan, cooling_coil, heating_coil = args
      fan_coil = native_zone_hvac_four_pipe_fan_coil_new.call(model)
      unless fan_coil.setAvailabilitySchedule(availability_schedule) &&
             fan_coil.setSupplyAirFan(fan) &&
             fan_coil.setCoolingCoil(cooling_coil) &&
             fan_coil.setHeatingCoil(heating_coil)
        fan_coil.remove
        raise 'Failed to initialize ZoneHVACFourPipeFanCoil.'
      end

      EPModelCompatibility.record_outdoor_air_node_list_entries(fan_coil)
      return fan_coil
    end

    expose_classes(:AirTerminalSingleDuctUncontrolled, :CoilHeatingElectricMultiStageStageData)

    # EPModel addBranchForZone removes any ZoneHVACIdealLoadsAirSystem from the zone (a port of OpenStudio 3.x
    # clearing the legacy ThermalZone useIdealAirLoads flag), which drops the ideal air system that serves the
    # unconditioned load fraction. Detach those systems first, then restore their priorities and fraction schedules.
    native_add_branch_for_zone = OpenStudio::EPModel::AirLoopHVAC.instance_method(:addBranchForZone)
    OpenStudio::EPModel::AirLoopHVAC.define_method(:addBranchForZone) do |thermal_zone, *args|
      list = EPModelCompatibility.zone_equipment_list(thermal_zone)
      ideal_air_systems = thermal_zone.equipment.filter_map do |equipment|
        ideal_air = equipment.to_ZoneHVACIdealLoadsAirSystem
        next unless ideal_air.is_initialized

        ideal_air = ideal_air.get
        { object: ideal_air, clg_priority: list.coolingPriority(ideal_air), htg_priority: list.heatingPriority(ideal_air),
          clg_sch: list.sequentialCoolingFractionSchedule(ideal_air), htg_sch: list.sequentialHeatingFractionSchedule(ideal_air) }
      end
      ideal_air_systems.each { |ideal_air| ideal_air[:object].removeFromThermalZone }

      result = native_add_branch_for_zone.bind(self).call(thermal_zone, *args)

      ideal_air_systems.each do |ideal_air|
        object = ideal_air[:object]
        object.addToThermalZone(thermal_zone)
        list = EPModelCompatibility.zone_equipment_list(thermal_zone)
        list.setCoolingPriority(object, ideal_air[:clg_priority])
        list.setHeatingPriority(object, ideal_air[:htg_priority])
        list.setSequentialCoolingFractionSchedule(object, ideal_air[:clg_sch].get) if ideal_air[:clg_sch].is_initialized
        list.setSequentialHeatingFractionSchedule(object, ideal_air[:htg_sch].get) if ideal_air[:htg_sch].is_initialized
      end
      result
    end

    unless OpenStudio::EPModel::AirLoopHVAC.method_defined?(:multiAddBranchForZone)
      OpenStudio::EPModel::AirLoopHVAC.define_method(:multiAddBranchForZone) do |thermal_zone, air_terminal|
        addBranchForZone(thermal_zone, air_terminal)
      end
    end

    # EPModel's AirLoopHVAC and FanSystemModel constructors create an unnamed Schedule:Constant as the availability schedule,
    # which is orphaned once a real schedule is set. Default to alwaysOnDiscreteSchedule (as 3.12 does) and remove it.
    [OpenStudio::EPModel::AirLoopHVAC, OpenStudio::EPModel::FanSystemModel].each do |model_class|
      native_new = model_class.method(:new)
      model_class.define_singleton_method(:new) do |model|
        constants_before = model.getScheduleConstants.map { |schedule| schedule.handle.to_s }
        object = native_new.call(model)
        raise "Could not set default availability schedule for '#{object.name}'." unless object.setAvailabilitySchedule(model.alwaysOnDiscreteSchedule)

        model.getScheduleConstants.each do |schedule|
          schedule.remove if !constants_before.include?(schedule.handle.to_s) && schedule.sources.empty?
        end
        object
      end
    end

    # EPModel's constructor takes only the model; like OpenStudio 3.12's (model, availability_schedule), set the schedule.
    OpenStudio::EPModel::EvaporativeCoolerDirectResearchSpecial.singleton_class.prepend(Module.new do
      def new(model, availability_schedule = nil)
        evap_cooler = super(model)
        if (not availability_schedule.nil?) && (not evap_cooler.setAvailabilitySchedule(availability_schedule))
          raise 'Could not set availability schedule for EvaporativeCoolerDirectResearchSpecial.'
        end

        evap_cooler
      end
    end)

    # EPModel rejects schedules with discrete OnOff type limits (e.g., alwaysOnDiscreteSchedule, which HPXML uses to make
    # evaporative cooler loops 100% outdoor air) as incompatible, and logs an error; OpenStudio 3.12 and EnergyPlus accept
    # them, so write the field pointer directly for discrete schedules without calling the native setter.
    native_set_min_oa_fraction_schedule = OpenStudio::EPModel::ControllerOutdoorAir.instance_method(:setMinimumFractionofOutdoorAirSchedule)
    OpenStudio::EPModel::ControllerOutdoorAir.define_method(:setMinimumFractionofOutdoorAirSchedule) do |schedule|
      limits = schedule.scheduleTypeLimits
      discrete = limits.is_initialized && limits.get.numericType.to_s.casecmp?('Discrete')
      next native_set_min_oa_fraction_schedule.bind(self).call(schedule) unless discrete

      EPModelCompatibility.set_pointer(self, 'Minimum Fraction of Outdoor Air Schedule Name', schedule)
    end

    # EPModel's constructor takes only the model and creates a default ControllerOutdoorAir; like OpenStudio 3.12's
    # (model, controller), set the given controller and remove the orphaned default (EnergyPlus rejects it without nodes).
    OpenStudio::EPModel::AirLoopHVACOutdoorAirSystem.singleton_class.prepend(Module.new do
      def new(model, controller = nil)
        oa_system = super(model)
        outboard_oa_node = oa_system.outboardOANode
        EPModelCompatibility.record_outdoor_air_node_list_node(model, outboard_oa_node.get) if outboard_oa_node.is_initialized
        return oa_system if controller.nil?

        default_controller = oa_system.getControllerOutdoorAir
        raise 'Could not set ControllerOutdoorAir for AirLoopHVACOutdoorAirSystem.' unless oa_system.setControllerOutdoorAir(controller)

        default_controller.remove if default_controller.handle.to_s != controller.handle.to_s
        oa_system
      end
    end)

    # EPModel's constructor leaves the required capacity-per-floor-area and autosized-capacity-fraction fields blank, so
    # ZoneHVACBaseboardConvectiveWater#setHeatingCoil (which copies them from the given coil) logs BOOST_ASSERTs.
    # Initialize them as OpenStudio 3.12's constructor does.
    OpenStudio::EPModel::CoilHeatingWaterBaseboard.singleton_class.prepend(Module.new do
      def new(*args)
        coil = super
        coil.setHeatingDesignCapacityPerFloorArea(0.0)
        coil.setFractionofAutosizedHeatingDesignCapacity(0.8)
        coil
      end
    end)

    # 3.12 returns efficiency as a double (E+ default 1.0); EPModel returns an OptionalDouble.
    native_baseboard_efficiency = OpenStudio::EPModel::ZoneHVACBaseboardConvectiveElectric.instance_method(:efficiency)
    OpenStudio::EPModel::ZoneHVACBaseboardConvectiveElectric.define_method(:efficiency) do
      efficiency = native_baseboard_efficiency.bind(self).call
      efficiency.is_initialized ? efficiency.get : 1.0
    end

    unless OpenStudio::EPModel::CoilHeatingElectricMultiStage.method_defined?(:addStage)
      OpenStudio::EPModel::CoilHeatingElectricMultiStage.define_method(:addStage) do |stage|
        capacity = stage.nominalCapacity.is_initialized ? stage.nominalCapacity.get : 'Autosize'
        next false unless EPModelCompatibility.push_extensible_group(self, [stage.efficiency, capacity])

        setInt(iddObject.getFieldIndex('Number of Stages').get, numExtensibleGroups)
      end
    end

    unless OpenStudio::EPModel::CoilHeatingElectricMultiStage.method_defined?(:stages)
      OpenStudio::EPModel::CoilHeatingElectricMultiStage.define_method(:stages) do
        extensibleGroups.map do |group|
          capacity = group.getDouble(1)
          EPModelCompatibility::CoilHeatingElectricMultiStageStageData.new(efficiency: group.getDouble(0).get,
                                                                           nominal_capacity: capacity.is_initialized ? capacity.get : nil)
        end
      end
    end

    # Reads back the UnitarySystemPerformance:Multispeed written by the setDesignSpecificationMultispeedObject shim.
    unless OpenStudio::EPModel::AirLoopHVACUnitarySystem.method_defined?(:designSpecificationMultispeedObject)
      OpenStudio::EPModel::AirLoopHVACUnitarySystem.define_method(:designSpecificationMultispeedObject) do
        performance_name = getString(iddObject.getFieldIndex('Design Specification Multispeed Object Name').get).to_s
        object = model.getObjectsByType(OpenStudio::IddObjectType.new('UnitarySystemPerformance_Multispeed')).find do |performance|
          performance.name.to_s.casecmp(performance_name).zero?
        end
        EPModelCompatibility::OptionalFacade.new(object.nil? ? nil : EPModelCompatibility::UnitarySystemPerformanceMultispeed.from_workspace_object(model, object))
      end
    end

    # Native speeds materializes transient SpeedData objects and can crash.
    # Read the fields used by HPXML directly from the coil's ordered IDF groups.
    { OpenStudio::EPModel::CoilHeatingWaterToAirHeatPumpVariableSpeedEquationFit => 'Heating',
      OpenStudio::EPModel::CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit => 'Cooling' }.each do |coil_class, mode|
      coil_class.define_method(:speeds) do
        fields = iddObject.extensibleGroup.map(&:name).each_with_index.to_h
        extensibleGroups.map { |group| EPModelCompatibility::WaterToAirHeatPumpSpeed.new(group, fields, mode) }
      end
    end

    # EPModel SDK gap: TableLookup#independentVariables returns a SWIG vector with no Ruby accessors.
    OpenStudio::EPModel::TableLookup.define_method(:independentVariables) do
      variable_list = getTarget(iddObject.getFieldIndex('Independent Variable List Name').get)
      next [] unless variable_list.is_initialized

      variable_list.get.extensibleGroups.map do |group|
        target = group.to_WorkspaceExtensibleGroup.get.getTarget(0)
        model.getTableIndependentVariable(target.get.handle).get
      end
    end

    native_fan_add_speed = OpenStudio::EPModel::FanSystemModel.instance_method(:addSpeed)
    OpenStudio::EPModel::FanSystemModel.define_method(:addSpeed) do |*args|
      return false unless native_fan_add_speed.bind(self).call(*args)

      # Native addSpeed writes the speed groups but does not update the count.
      field_index = iddObject.getFieldIndex('Number of Speeds').get
      raise "Could not set the number of speeds for fan '#{name}'." unless setInt(field_index, numExtensibleGroups)

      true
    end

    OpenStudio::EPModel::FanSystemModel.define_method(:numberofSpeeds) do
      field_index = iddObject.getFieldIndex('Number of Speeds')
      return 1 unless field_index.is_initialized

      speed_count = getInt(field_index.get)
      speed_count.is_initialized ? speed_count.get : 1
    end

    OpenStudio::EPModel::ZoneHVACDehumidifierDX.define_method(:setAvailabilitySchedule) do |schedule|
      EPModelCompatibility.set_pointer(self, 'Availability Schedule Name', schedule)
    end

    # EPModel doesn't initialize the vertical properties object's required grout and pipe heat capacities; use the
    # legacy ForwardTranslator defaults.
    native_ground_heat_exchanger_vertical_new = OpenStudio::EPModel::GroundHeatExchangerVertical.method(:new)
    OpenStudio::EPModel::GroundHeatExchangerVertical.define_singleton_method(:new) do |*args|
      exchanger = native_ground_heat_exchanger_vertical_new.call(*args)
      properties_index = exchanger.iddObject.getFieldIndex('GHE:Vertical:Properties Object Name')
      raise 'Ground heat exchanger properties field is missing.' unless properties_index.is_initialized

      properties = exchanger.getTarget(properties_index.get)
      raise 'Ground heat exchanger properties are missing.' unless properties.is_initialized

      { 'Grout Thermal Heat Capacity' => 3.90e6, 'Pipe Thermal Heat Capacity' => 1.77e6 }.each do |field_name, value|
        index = properties.get.iddObject.getFieldIndex(field_name)
        raise "Missing ground heat exchanger #{field_name} field." unless index.is_initialized
        next if properties.get.getDouble(index.get).is_initialized

        raise "Could not set ground heat exchanger #{field_name}." unless properties.get.setDouble(index.get, value)
      end
      exchanger
    end

    # GroundHeatExchanger:Vertical has no ground temperature field; use the Xing undisturbed ground temperature model's
    # average soil surface temperature (for other models, the setter returns false and the getter an empty optional).
    xing_ground_temperature_model = lambda do |exchanger|
      xing = exchanger.undisturbedGroundTemperatureModel.to_SiteGroundTemperatureUndisturbedXing
      xing.is_initialized ? xing.get : nil
    rescue StandardError # not an Xing model
      nil
    end

    unless OpenStudio::EPModel::GroundHeatExchangerVertical.method_defined?(:setGroundTemperature)
      OpenStudio::EPModel::GroundHeatExchangerVertical.define_method(:setGroundTemperature) do |temperature|
        xing = xing_ground_temperature_model.call(self)
        next false if xing.nil?

        xing.setAverageSoilSurfaceTemperature(temperature)
        true
      end
    end

    unless OpenStudio::EPModel::GroundHeatExchangerVertical.method_defined?(:groundTemperature)
      OpenStudio::EPModel::GroundHeatExchangerVertical.define_method(:groundTemperature) do
        xing = xing_ground_temperature_model.call(self)
        xing.nil? ? OpenStudio::OptionalDouble.new : OpenStudio::OptionalDouble.new(xing.averageSoilSurfaceTemperature)
      end
    end

    # GroundHeatExchanger:Vertical has no maximum length of simulation field: the setter is a no-op and the getter
    # returns 1.
    unless OpenStudio::EPModel::GroundHeatExchangerVertical.method_defined?(:setMaximumLengthofSimulation)
      OpenStudio::EPModel::GroundHeatExchangerVertical.define_method(:setMaximumLengthofSimulation) do |_value|
        true
      end
    end

    unless OpenStudio::EPModel::GroundHeatExchangerVertical.method_defined?(:maximumLengthofSimulation)
      OpenStudio::EPModel::GroundHeatExchangerVertical.define_method(:maximumLengthofSimulation) do
        OpenStudio::OptionalInt.new(1)
      end
    end

    # --------------------------------------------------------------------------------------------------------------------
    # Plant loops and water heating
    # --------------------------------------------------------------------------------------------------------------------

    def self.get_water_use_equipments(water_use_connections)
      field_index = water_use_connections.iddObject.getFieldIndex('Water Use Equipment Name')
      raise "Could not find Water Use Equipment Name field for '#{water_use_connections.name}'." unless field_index.is_initialized

      water_use_equipments = []
      water_use_connections.numExtensibleGroups.times do |index|
        group = water_use_connections.getExtensibleGroup(index).to_WorkspaceExtensibleGroup
        next unless group.is_initialized

        # Extensible-group fields use local indices, unlike the parent object's field index.
        target = group.get.getTarget(0)
        next unless target.is_initialized

        water_use_equipment = target.get.to_WaterUseEquipment
        water_use_equipments << water_use_equipment.get if water_use_equipment.is_initialized
      end
      return water_use_equipments
    end

    def self.get_scheduled_setpoint_managers(node)
      node.model.getModelObjects.select do |object|
        next false unless object.iddObject.name.to_s == 'SetpointManager:Scheduled'

        setpoint_manager = object.to_SetpointManagerScheduled
        next false unless setpoint_manager.is_initialized

        setpoint_node = setpoint_manager.get.setpointNode
        setpoint_node.is_initialized && setpoint_node.get.handle.to_s == node.handle.to_s
      end.map do |object|
        object.to_SetpointManagerScheduled.get
      end
    end

    def self.get_boiler_plant_loop(model, boiler)
      model.getPlantLoops.find do |candidate|
        candidate.supplyComponents.any? { |component| component.handle.to_s == boiler.handle.to_s }
      end || fail("Could not find PlantLoop for boiler '#{boiler.name}'.")
    end

    def self.build_boiler_plant_loop_copy(model, plant_loop)
      boiler = plant_loop.supplyComponents.find { |component| component.to_BoilerHotWater.is_initialized }
      raise "Could not find BoilerHotWater on PlantLoop '#{plant_loop.name}'." if boiler.nil?

      boiler = clone_model_object(boiler.to_BoilerHotWater.get, model).to_BoilerHotWater
      raise "Could not clone BoilerHotWater on PlantLoop '#{plant_loop.name}'." unless boiler.is_initialized

      boiler = boiler.get

      plant_loop_copy = OpenStudio::Model::PlantLoop.new(model)
      raise "Could not name copied boiler PlantLoop '#{plant_loop.name}'." unless plant_loop_copy.setName("#{plant_loop.name} DHW")

      copy_boiler_plant_loop_properties(plant_loop, plant_loop_copy)

      pump = plant_loop.supplyComponents.find { |component| component.to_PumpVariableSpeed.is_initialized }
      unless pump.nil?
        source_pump = pump.to_PumpVariableSpeed.get
        pump = clone_model_object(source_pump, model).to_PumpVariableSpeed
        raise "Could not clone pump on PlantLoop '#{plant_loop.name}'." unless pump.is_initialized

        pump = pump.get
        pump_name_number = 1
        pump_name = "#{source_pump.name} #{pump_name_number}"
        while model.getModelObjects.any? { |object| object.name.to_s.casecmp(pump_name).zero? }
          pump_name_number += 1
          pump_name = "#{source_pump.name} #{pump_name_number}"
        end
        raise "Could not name cloned pump on PlantLoop '#{plant_loop_copy.name}'." unless pump.setName(pump_name)
        raise "Could not attach cloned pump to PlantLoop '#{plant_loop_copy.name}'." unless pump.addToNode(plant_loop_copy.supplyInletNode)
      end
      raise "Could not attach cloned boiler to PlantLoop '#{plant_loop_copy.name}'." unless plant_loop_copy.addSupplyBranchForComponent(boiler)

      supply_bypass = Model.add_pipe_adiabatic(model)
      raise "Could not add supply bypass to PlantLoop '#{plant_loop_copy.name}'." unless plant_loop_copy.addSupplyBranchForComponent(supply_bypass)

      supply_outlet_pipe = Model.add_pipe_adiabatic(model)
      raise "Could not add supply outlet pipe to PlantLoop '#{plant_loop_copy.name}'." unless supply_outlet_pipe.addToNode(plant_loop_copy.supplyOutletNode)

      demand_bypass = Model.add_pipe_adiabatic(model)
      raise "Could not add demand bypass to PlantLoop '#{plant_loop_copy.name}'." unless plant_loop_copy.addDemandBranchForComponent(demand_bypass)

      demand_inlet_pipe = Model.add_pipe_adiabatic(model)
      raise "Could not add demand inlet pipe to PlantLoop '#{plant_loop_copy.name}'." unless demand_inlet_pipe.addToNode(plant_loop_copy.demandInletNode)

      demand_outlet_pipe = Model.add_pipe_adiabatic(model)
      raise "Could not add demand outlet pipe to PlantLoop '#{plant_loop_copy.name}'." unless demand_outlet_pipe.addToNode(plant_loop_copy.demandOutletNode)

      sizing_plant = plant_loop_copy.sizingPlant
      setpoint_schedule = Model.add_schedule_constant(
        model,
        name: "#{plant_loop_copy.name} setpoint",
        value: sizing_plant.designLoopExitTemperature,
        limits: EPlus::ScheduleTypeLimitsTemperature
      )
      setpoint_manager = OpenStudio::Model::SetpointManagerScheduled.new(model, setpoint_schedule)
      raise "Could not add setpoint manager to PlantLoop '#{plant_loop_copy.name}'." unless setpoint_manager.addToNode(plant_loop_copy.supplyOutletNode)

      return plant_loop_copy
    end

    def self.add_baseboard_coil_to_plant_loop(plant_loop, baseboard, thermal_zone)
      raise "Could not add baseboard '#{baseboard.name}' to ThermalZone '#{thermal_zone.name}'." unless baseboard.addToThermalZone(thermal_zone)

      heating_coil = baseboard.heatingCoil.to_CoilHeatingWaterBaseboard
      raise "Could not find heating coil for baseboard '#{baseboard.name}'." unless heating_coil.is_initialized
      raise "Could not add baseboard coil for '#{baseboard.name}' to PlantLoop '#{plant_loop.name}'." unless plant_loop.addDemandBranchForComponent(heating_coil.get)
    end

    def self.copy_boiler_plant_loop_properties(source, target)
      target.setLoadDistributionScheme(source.loadDistributionScheme)
      target.setFluidType(source.fluidType)
      target.setGlycolConcentration(source.glycolConcentration) if source.fluidType == EPlus::FluidPropyleneGlycol
      target.setMaximumLoopTemperature(source.maximumLoopTemperature)
      target.setMinimumLoopTemperature(source.minimumLoopTemperature)
      if source.isMaximumLoopFlowRateAutosized
        target.autosizeMaximumLoopFlowRate
      elsif source.maximumLoopFlowRate.is_initialized
        target.setMaximumLoopFlowRate(source.maximumLoopFlowRate.get)
      end
      if source.isMinimumLoopFlowRateAutosized
        target.autosizeMinimumLoopFlowRate
      elsif source.minimumLoopFlowRate.is_initialized
        target.setMinimumLoopFlowRate(source.minimumLoopFlowRate.get)
      end
      if source.isPlantLoopVolumeAutocalculated
        target.autocalculatePlantLoopVolume
      elsif source.plantLoopVolume.is_initialized
        target.setPlantLoopVolume(source.plantLoopVolume.get)
      end
      target.setCommonPipeSimulation(source.commonPipeSimulation) unless source.isCommonPipeSimulationDefaulted

      source_sizing = source.sizingPlant
      target_sizing = target.sizingPlant
      target_sizing.setLoopType(source_sizing.loopType)
      target_sizing.setDesignLoopExitTemperature(source_sizing.designLoopExitTemperature)
      target_sizing.setLoopDesignTemperatureDifference(source_sizing.loopDesignTemperatureDifference)
      target_sizing.setSizingOption(source_sizing.sizingOption)
      target_sizing.setZoneTimestepsinAveragingWindow(source_sizing.zoneTimestepsinAveragingWindow)
      target_sizing.setCoincidentSizingFactorMode(source_sizing.coincidentSizingFactorMode)

      raise "Could not copy availability managers for PlantLoop '#{target.name}'." unless target.setAvailabilityManagers(source.availabilityManagers)
    end

    def self.detach_water_heater_branch_for_move(tank, node)
      loop = tank.plantLoop
      return unless loop.is_initialized

      plant_loop = loop.get
      branch_list = plant_loop.getTarget(plant_loop.iddObject.getFieldIndex('Plant Side Branch List Name').get).get
      equipment_groups = branch_list.extensibleGroups.to_a[1...-1]
      return if equipment_groups.nil?

      source_branch = nil
      destination_branch = nil
      equipment_groups.each do |group|
        branch = group.to_WorkspaceExtensibleGroup.get.getTarget(0).get
        branch.extensibleGroups.each do |component|
          next unless ['WaterHeater:Mixed', 'WaterHeater:Stratified'].include?(component.getString(0).to_s)

          entry = component.to_WorkspaceExtensibleGroup.get
          component_target = entry.getTarget(1)
          next unless component_target.is_initialized

          if component_target.get.handle == tank.handle
            source_branch = branch
          else
            outlet = entry.getTarget(3)
            destination_branch = branch if outlet.is_initialized && outlet.get.handle == node.handle
          end
        end
      end
      return if source_branch.nil? || destination_branch.nil? || source_branch.handle == destination_branch.handle
      return unless source_branch.numExtensibleGroups == 1

      # The native move detaches the tank but leaves the old branch in the loop.
      unless plant_loop.removeSupplyBranchWithComponent(tank)
        fail "Could not remove the original supply branch for '#{tank.name}'."
      end

      true
    end

    native_setpoint_manager_scheduled_new = OpenStudio::EPModel::SetpointManagerScheduled.method(:new)
    OpenStudio::EPModel::SetpointManagerScheduled.define_singleton_method(:new) do |*args|
      if args.length == 2
        setpoint_manager = native_setpoint_manager_scheduled_new.call(args[0])
        unless setpoint_manager.setSchedule(args[1])
          setpoint_manager.remove
          raise 'Unable to set the SetpointManagerScheduled schedule.'
        end
        setpoint_manager
      else
        native_setpoint_manager_scheduled_new.call(*args)
      end
    end

    # EPModel SDK gap: most availability manager classes (e.g., AvailabilityManagerDifferentialThermostat) do not derive
    # from AvailabilityManager, so native PlantLoop#addAvailabilityManager rejects them. Append them to the loop's
    # AvailabilityManagerAssignmentList (creating it if needed) by object type and name instead.
    native_plant_loop_add_availability_manager = OpenStudio::EPModel::PlantLoop.instance_method(:addAvailabilityManager)
    OpenStudio::EPModel::PlantLoop.define_method(:addAvailabilityManager) do |availability_manager, *args|
      if availability_manager.is_a?(OpenStudio::EPModel::AvailabilityManager)
        next native_plant_loop_add_availability_manager.bind(self).call(availability_manager, *args)
      end

      list_index = iddObject.getFieldIndex('Availability Manager List Name').get
      list = getTarget(list_index)
      if list.is_initialized
        list = list.get
      else
        list = OpenStudio::EPModel::AvailabilityManagerAssignmentList.new(model)
        list.setName("#{nameString} Availability Manager List")
        raise "Could not assign availability manager list to '#{nameString}'." unless setPointer(list_index, list.handle)
      end

      group = list.pushExtensibleGroup
      fields_set = group.setString(0, availability_manager.iddObject.name)
      fields_set &&= (group.to_WorkspaceExtensibleGroup.get.setPointer(1, availability_manager.handle) || group.setString(1, availability_manager.nameString))
      unless fields_set
        list.eraseExtensibleGroup(group.groupIndex)
        next false
      end

      true
    end

    # EPModel differential thermostat availability managers have node fields but no setters.
    { setHotNode: 'Hot Node Name', setColdNode: 'Cold Node Name' }.each do |method_name, field_name|
      next if OpenStudio::EPModel::AvailabilityManagerDifferentialThermostat.method_defined?(method_name)

      OpenStudio::EPModel::AvailabilityManagerDifferentialThermostat.define_method(method_name) do |node|
        next true if EPModelCompatibility.set_pointer(self, field_name, node)

        setString(iddObject.getFieldIndex(field_name).get, node.nameString)
      end
    end

    native_follow_ground_add_to_node = OpenStudio::EPModel::SetpointManagerFollowGroundTemperature.instance_method(:addToNode)
    OpenStudio::EPModel::SetpointManagerFollowGroundTemperature.define_method(:addToNode) do |node|
      return true if native_follow_ground_add_to_node.bind(self).call(node)

      plant_loop = node.plantLoop
      return false unless plant_loop.is_initialized && node.model == model
      return false unless plant_loop.get.supplyOutletNode.handle == node.handle

      EPModelCompatibility.set_pointer(self, 'Setpoint Node or NodeList Name', node)
    end

    OpenStudio::EPModel::PlantLoop.define_method(:setGlycolFluidType) do |glycol_type, concentration|
      raise ArgumentError, 'Glycol concentration must be an integer between 0 and 100.' unless concentration.is_a?(Integer) && concentration.between?(0, 100)

      raise "Unsupported glycol type '#{glycol_type}'." unless ['PropyleneGlycol', 'EthyleneGlycol'].include?(glycol_type)

      fluid_name = "#{glycol_type}_#{concentration}"
      [
        ['FluidProperties_GlycolConcentration', { 'Name' => fluid_name, 'Glycol Type' => glycol_type, 'Glycol Concentration' => concentration * 0.01 }],
        ['FluidProperties_Name', { 'Fluid Name' => fluid_name, 'Fluid Type' => 'Glycol' }]
      ].each do |type, fields|
        idd_type = OpenStudio::IddObjectType.new(type)
        existing = model.getObjectsByType(idd_type).find { |object| object.name.to_s.casecmp(fluid_name).zero? }
        next unless existing.nil?

        object = OpenStudio::IdfObject.new(idd_type)
        fields.each do |field_name, value|
          index = object.iddObject.getFieldIndex(field_name)
          raise "Missing #{type} field '#{field_name}'." unless index.is_initialized

          success = value.is_a?(Numeric) ? object.setDouble(index.get, value) : object.setString(index.get, value)
          raise "Could not set #{type} field '#{field_name}'." unless success
        end
        raise "Could not add #{type} '#{fluid_name}'." unless model.addObject(object).is_initialized
      end

      fluid_type_index = iddObject.getFieldIndex('Fluid Type')
      user_fluid_index = iddObject.getFieldIndex('User Defined Fluid Type')
      success = fluid_type_index.is_initialized && user_fluid_index.is_initialized
      success &&= setString(fluid_type_index.get, 'UserDefinedFluidType')
      success &&= setString(user_fluid_index.get, fluid_name)
      raise "Could not set user-defined glycol on PlantLoop '#{name}'." unless success

      true
    end

    # Report the glycol type (as 3.12 does) when setGlycolFluidType stored it as a user-defined fluid.
    native_plant_loop_fluid_type = OpenStudio::EPModel::PlantLoop.instance_method(:fluidType)
    OpenStudio::EPModel::PlantLoop.define_method(:fluidType) do
      fluid_type = native_plant_loop_fluid_type.bind(self).call
      next fluid_type unless fluid_type == 'UserDefinedFluidType'

      fluid_name = getString(iddObject.getFieldIndex('User Defined Fluid Type').get).to_s
      glycol = model.getObjectsByType(OpenStudio::IddObjectType.new('FluidProperties_GlycolConcentration')).find { |object| object.name.to_s.casecmp(fluid_name).zero? }
      glycol.nil? ? fluid_type : glycol.getString(glycol.iddObject.getFieldIndex('Glycol Type').get).to_s
    end

    [:heater1SetpointTemperatureSchedule, :heater2SetpointTemperatureSchedule].each do |method_name|
      native_getter = OpenStudio::EPModel::WaterHeaterStratified.instance_method(method_name)
      OpenStudio::EPModel::WaterHeaterStratified.define_method(method_name) do
        native_getter.bind(self).call.get
      end
    end

    native_wrapped_hpwh_new = OpenStudio::EPModel::WaterHeaterHeatPumpWrappedCondenser.method(:new)
    OpenStudio::EPModel::WaterHeaterHeatPumpWrappedCondenser.define_singleton_method(:new) do |*args|
      if args.length != 6
        return native_wrapped_hpwh_new.call(*args)
      end

      model, coil, tank, fan, setpoint_schedule, availability_schedule = args
      # Avoid creating the model-only constructor's default components.
      idf_object = OpenStudio::IdfObject.new('WaterHeater:HeatPump:WrappedCondenser'.to_IddObjectType)
      hpwh = model.addObject(idf_object).get.to_WaterHeaterHeatPumpWrappedCondenser.get
      unless hpwh.setInletAirConfiguration('Schedule') &&
             hpwh.setDXCoil(coil) &&
             hpwh.setTank(tank) &&
             hpwh.setFan(fan) &&
             hpwh.setCompressorSetpointTemperatureSchedule(setpoint_schedule) &&
             hpwh.setAvailabilitySchedule(availability_schedule)
        hpwh.remove
        raise 'Failed to initialize WaterHeaterHeatPumpWrappedCondenser.'
      end

      return hpwh
    end

    [OpenStudio::EPModel::WaterHeaterMixed, OpenStudio::EPModel::WaterHeaterStratified].each do |tank_class|
      native_add_to_node = tank_class.instance_method(:addToNode)
      tank_class.define_method(:addToNode) do |node|
        detached = EPModelCompatibility.detach_water_heater_branch_for_move(self, node)
        added = native_add_to_node.bind(self).call(node)
        fail "Could not reattach '#{name}' after removing its original supply branch." if detached && !added

        added
      end
    end

    unless OpenStudio::EPModel::CoilWaterHeatingDesuperheater.method_defined?(:addToHeatRejectionTarget)
      OpenStudio::EPModel::CoilWaterHeatingDesuperheater.define_method(:addToHeatRejectionTarget) do |tank|
        tank_type = tank.iddObject.name.to_s
        unless ['WaterHeater:Mixed', 'WaterHeater:Stratified'].include?(tank_type)
          raise ArgumentError, "Unsupported desuperheater tank type '#{tank_type}'."
        end

        inlet = OpenStudio::EPModel::Node.new(model)
        outlet = OpenStudio::EPModel::Node.new(model)
        unless EPModelCompatibility.set_pointer(self, 'Tank Name', tank) &&
               setString(iddObject.getFieldIndex('Tank Object Type').get, tank_type) &&
               EPModelCompatibility.set_pointer(self, 'Water Inlet Node Name', inlet) &&
               EPModelCompatibility.set_pointer(self, 'Water Outlet Node Name', outlet) &&
               EPModelCompatibility.set_pointer(tank, 'Source Side Inlet Node Name', outlet) &&
               EPModelCompatibility.set_pointer(tank, 'Source Side Outlet Node Name', inlet)
          raise "Could not connect desuperheater '#{name}' to tank '#{tank.name}'."
        end

        true
      end
    end

    define_target_getters(OpenStudio::EPModel::CoilWaterHeatingDesuperheater, { heatRejectionTarget: ['Tank Name'] })

    native_desuperheater_set_heating_source = OpenStudio::EPModel::CoilWaterHeatingDesuperheater.instance_method(:setHeatingSource)
    OpenStudio::EPModel::CoilWaterHeatingDesuperheater.define_method(:setHeatingSource) do |coil|
      unless native_desuperheater_set_heating_source.bind(self).call(coil) &&
             setString(iddObject.getFieldIndex('Heating Source Object Type').get, coil.iddObject.name.to_s)
        raise "Could not set the heating source for desuperheater '#{name}'."
      end

      true
    end

    OpenStudio::EPModel::WaterUseConnections.define_method(:waterUseEquipment) do
      EPModelCompatibility.get_water_use_equipments(self)
    end

    # EPModel solar collectors have a Surface Name field but no setter; the surface may be a ShadingSurface façade
    # over a Shading:Building:Detailed object (see the ShadingSurface.new shim).
    [OpenStudio::EPModel::SolarCollectorFlatPlateWater, OpenStudio::EPModel::SolarCollectorIntegralCollectorStorage].each do |collector_class|
      define_pointer_setters(collector_class, { setSurface: 'Surface Name' }, strict: true)
    end

    # EPModel ICS collectors don't create or expose their IntegralCollectorStorageParameters object; the getter creates
    # and links one when missing.
    ics_performance_field = 'IntegralCollectorStorageParameters Name'
    define_pointer_setters(OpenStudio::EPModel::SolarCollectorIntegralCollectorStorage, { setSolarCollectorPerformance: ics_performance_field }, strict: true)
    unless OpenStudio::EPModel::SolarCollectorIntegralCollectorStorage.method_defined?(:solarCollectorPerformance)
      OpenStudio::EPModel::SolarCollectorIntegralCollectorStorage.define_method(:solarCollectorPerformance) do
        target = getTarget(iddObject.getFieldIndex(ics_performance_field).get)
        next model.getSolarCollectorPerformanceIntegralCollectorStorage(target.get.handle).get if target.is_initialized

        performance = OpenStudio::EPModel::SolarCollectorPerformanceIntegralCollectorStorage.new(model)
        setSolarCollectorPerformance(performance)
        performance
      end
    end

    # --------------------------------------------------------------------------------------------------------------------
    # Electric load centers, generators, and storage
    # --------------------------------------------------------------------------------------------------------------------

    # Electric load center, battery, and microturbine accessors missing from EPModel. Like OpenStudio 3.x, the storage
    # power fraction schedule setters supply Fractional type limits to schedules without them.
    load_center = OpenStudio::EPModel::ElectricLoadCenterDistribution
    define_pointer_setters(load_center, { setElectricalStorage: 'Electrical Storage Object Name',
                                          setStorageChargePowerFractionSchedule: ['Storage Charge Power Fraction Schedule Name', 'Fractional'],
                                          setStorageDischargePowerFractionSchedule: ['Storage Discharge Power Fraction Schedule Name', 'Fractional'],
                                          setStorageConverter: 'Storage Converter Object Name' }, strict: true)
    define_target_getters(load_center, { inverter: ['Inverter Name'], electricalStorage: ['Electrical Storage Object Name'],
                                         storageChargePowerFractionSchedule: ['Storage Charge Power Fraction Schedule Name', :to_Schedule, OpenStudio::EPModel::OptionalSchedule],
                                         storageDischargePowerFractionSchedule: ['Storage Discharge Power Fraction Schedule Name', :to_Schedule, OpenStudio::EPModel::OptionalSchedule],
                                         storageConverter: ['Storage Converter Object Name', :to_ElectricLoadCenterStorageConverter,
                                                            OpenStudio::EPModel::OptionalElectricLoadCenterStorageConverter] })
    define_pointer_setters(OpenStudio::EPModel::ElectricLoadCenterStorageLiIonNMCBattery, { setThermalZone: 'Zone Name' })
    define_target_getters(OpenStudio::EPModel::ElectricLoadCenterStorageLiIonNMCBattery,
                          { thermalZone: ['Zone Name', :to_ThermalZone, OpenStudio::EPModel::OptionalThermalZone] })
    define_pointer_setters(OpenStudio::EPModel::GeneratorMicroTurbine,
                           { setElectricalPowerFunctionofTemperatureandElevationCurve: 'Electrical Power Function of Temperature and Elevation Curve Name',
                             setElectricalEfficiencyFunctionofTemperatureCurve: 'Electrical Efficiency Function of Temperature Curve Name',
                             setElectricalEfficiencyFunctionofPartLoadRatioCurve: 'Electrical Efficiency Function of Part Load Ratio Curve Name' }, strict: true)

    native_generator_pv_watts_new = OpenStudio::EPModel::GeneratorPVWatts.method(:new)
    OpenStudio::EPModel::GeneratorPVWatts.define_singleton_method(:new) do |*args|
      next native_generator_pv_watts_new.call(*args) if args.length != 2

      model, capacity = args
      generator = native_generator_pv_watts_new.call(model)
      unless generator.setDCSystemCapacity(capacity)
        generator.remove
        raise 'Failed to set GeneratorPVWatts DC system capacity.'
      end

      generator
    end

    unless load_center.method_defined?(:setInverter)
      load_center.define_method(:setInverter) do |inverter|
        raise "Could not attach inverter to '#{name}'." unless EPModelCompatibility.set_pointer(self, 'Inverter Name', inverter)

        # Direct IDF export does not infer a DC bus from the inverter.
        if isElectricalBussTypeDefaulted && !setElectricalBussType('DirectCurrentWithInverter')
          raise "Could not set the electrical bus type for '#{name}'."
        end

        true
      end
    end

    unless load_center.method_defined?(:generators)
      load_center.define_method(:generators) do
        list = getTarget(iddObject.getFieldIndex('Generator List Name').get)
        next [] unless list.is_initialized

        list.get.extensibleGroups.map do |group|
          group.to_WorkspaceExtensibleGroup.get.getTarget(0).get
        end
      end
    end

    unless load_center.method_defined?(:addGenerator)
      load_center.define_method(:addGenerator) do |generator|
        case generator
        when OpenStudio::EPModel::GeneratorMicroTurbine
          rated_power = generator.referenceElectricalPowerOutput
        when OpenStudio::EPModel::GeneratorPVWatts
          rated_power = generator.dcSystemCapacity
        else
          raise ArgumentError, 'The EPModel addGenerator shim supports only microturbines and PVWatts generators.'
        end

        if isGeneratorOperationSchemeTypeDefaulted && !setGeneratorOperationSchemeType('Baseload')
          raise "Could not set the generator operation scheme for '#{name}'."
        end

        list_index = iddObject.getFieldIndex('Generator List Name').get
        list = getTarget(list_index)
        if list.is_initialized
          generator_list = list.get
        else
          idf_object = OpenStudio::IdfObject.new('ElectricLoadCenter:Generators'.to_IddObjectType)
          idf_object.setName("#{name} Generators")
          generator_list = model.addObject(idf_object).get
          unless setPointer(list_index, generator_list.handle)
            generator_list.remove
            raise "Could not attach a generator list to '#{name}'."
          end
        end

        group = generator_list.pushExtensibleGroup.to_WorkspaceExtensibleGroup.get
        unless group.setPointer(0, generator.handle) &&
               group.setString(1, generator.iddObject.name.to_s) &&
               group.setDouble(2, rated_power)
          generator_list.eraseExtensibleGroup(group.groupIndex)
          raise "Could not add generator '#{generator.name}' to '#{name}'."
        end

        true
      end
    end

    # --------------------------------------------------------------------------------------------------------------------
    # EMS and output objects
    # --------------------------------------------------------------------------------------------------------------------

    class OutputMeter
      def initialize(model_or_object)
        if model_or_object.is_a?(OpenStudio::EPModel::Model)
          meter_type = OpenStudio::IddObjectType.new('Output_Meter')
          @object = model_or_object.addObject(OpenStudio::IdfObject.new(meter_type)).get
        else
          @object = model_or_object
        end
      end

      { name: 'Key Name', reportingFrequency: 'Reporting Frequency' }.each do |getter, field_name|
        define_method(getter) { @object.getString(@object.iddObject.getFieldIndex(field_name).get).get }
        define_method("set#{getter[0].upcase}#{getter[1..]}") { |value| @object.setString(@object.iddObject.getFieldIndex(field_name).get, value) }
      end
    end

    MonthlyVariableGroup = Struct.new(:variableOrMeterName, :aggregationType)

    expose_classes(:OutputMeter)

    # EPModel actuators store the actuated component's name as text, so renaming the component (e.g., in
    # prefix_object_names) breaks the reference. Record the component handle to refresh the name later.
    OpenStudio::EPModel::EnergyManagementSystemActuator.singleton_class.prepend(Module.new do
      def new(*args)
        actuator = super
        component = args.first
        if component.respond_to?(:handle) && component.respond_to?(:iddObject)
          EPModelCompatibility::ActuatedComponentHandles[actuator.handle.to_s] = component.handle.to_s
        end
        actuator
      end
    end)

    # EPModel's constructor takes the EMS variable name as text; OpenStudio 3.12's takes the EMS object, whose renames
    # propagate. Record the object handle so the addObjects shim can refresh the name after prefix_object_names.
    OpenStudio::EPModel::EnergyManagementSystemTrendVariable.singleton_class.prepend(Module.new do
      def new(model, ems_variable)
        return super if ems_variable.is_a?(String)

        trend_variable = super(model, ems_variable.name.to_s)
        EPModelCompatibility::TrendVariableEMSObjectHandles[trend_variable.handle.to_s] = ems_variable.handle.to_s
        trend_variable
      end
    end)

    OpenStudio::EPModel::EnergyManagementSystemGlobalVariable.define_method(:name) do
      group = extensibleGroups.first
      next '' if group.nil?

      variable_name = group.getString(0)
      variable_name.is_initialized ? variable_name.get : ''
    end

    OpenStudio::EPModel::EnergyManagementSystemGlobalVariable.define_method(:setName) do |new_name|
      group = extensibleGroups.first || pushExtensibleGroup
      next OpenStudio::OptionalString.new unless group.setString(0, new_name.to_s)

      OpenStudio::OptionalString.new(new_name.to_s)
    end

    # EPModel EMS programs and subroutines have no line accessors. addLine appends a ProgramLine group, removing CR/LF and
    # commas (which would split the IDF field) and keeping any ! comment as a field comment; like OpenStudio 3.x, lines
    # returns newline-terminated lines (with any comment) and setLines replaces them.
    [OpenStudio::EPModel::EnergyManagementSystemProgram, OpenStudio::EPModel::EnergyManagementSystemSubroutine].each do |program_class|
      unless program_class.method_defined?(:addLine)
        program_class.define_method(:addLine) do |line|
          program_line, *comments = line.delete("\r\n").split('!', -1)
          next false unless EPModelCompatibility.push_extensible_group(self, [program_line.to_s.strip.delete(',')])

          getExtensibleGroup(numExtensibleGroups - 1).setFieldComment(0, comments.join(', ')) unless comments.empty?
          true
        end
      end

      unless program_class.method_defined?(:lines)
        program_class.define_method(:lines) do
          extensibleGroups.map do |group|
            comment = group.fieldComment(0).to_s
            "#{group.getString(0)}#{comment.empty? ? '' : " #{comment}"}\n"
          end
        end
      end

      next if program_class.method_defined?(:setLines)

      program_class.define_method(:setLines) do |lines|
        clearExtensibleGroups
        lines.all? { |line| addLine(line) }
      end
    end

    # EPModel returns the sensor key name as an OptionalString; OpenStudio 3.x returns a String.
    OpenStudio::EPModel::EnergyManagementSystemSensor.define_method(:keyName) do
      getString(iddObject.getFieldIndex('Output:Variable or Output:Meter Index Key Name').get).to_s
    end

    # EPModel EMS output variables reference EMS variables by name only.
    unless OpenStudio::EPModel::EnergyManagementSystemOutputVariable.method_defined?(:emsVariableObject)
      OpenStudio::EPModel::EnergyManagementSystemOutputVariable.define_method(:emsVariableObject) do
        OpenStudio::EPModel::OptionalModelObject.new
      end
    end

    # The field is plain alpha (not an object reference) in the EnergyPlus IDD, so the program name doesn't follow renames
    # as in OpenStudio 3.12; record the program handle for rename tracking.
    unless OpenStudio::EPModel::EnergyManagementSystemOutputVariable.method_defined?(:setEMSProgramOrSubroutineName)
      OpenStudio::EPModel::EnergyManagementSystemOutputVariable.define_method(:setEMSProgramOrSubroutineName) do |program_or_subroutine|
        EPModelCompatibility::OutputVariableProgramHandles[handle.to_s] = program_or_subroutine.handle.to_s
        setString(iddObject.getFieldIndex('EMS Program or Subroutine Name').get, program_or_subroutine.nameString)
      end
    end

    [OpenStudio::EPModel::MeterCustom, OpenStudio::EPModel::MeterCustomDecrement].each do |meter_class|
      unless meter_class.method_defined?(:keyVarGroups)
        meter_class.define_method(:keyVarGroups) do
          extensibleGroups.map { |group| [group.getString(0).to_s, group.getString(1).to_s] }
        end
      end

      unless meter_class.method_defined?(:removeAllKeyVarGroups)
        meter_class.define_method(:removeAllKeyVarGroups) do
          clearExtensibleGroups
        end
      end

      next if meter_class.method_defined?(:addKeyVarGroup)

      meter_class.define_method(:addKeyVarGroup) do |key, output_variable_or_meter|
        EPModelCompatibility.push_extensible_group(self, [key, output_variable_or_meter])
      end
    end

    unless OpenStudio::EPModel::Model.method_defined?(:getOutputMeters)
      OpenStudio::EPModel::Model.define_method(:getOutputMeters) do
        getObjectsByType(OpenStudio::IddObjectType.new('Output_Meter')).map { |object| EPModelCompatibility::OutputMeter.new(object) }
      end
    end

    unless OpenStudio::EPModel::OutputTableMonthly.method_defined?(:numberofMonthlyVariableGroups)
      OpenStudio::EPModel::OutputTableMonthly.define_method(:numberofMonthlyVariableGroups) do
        numExtensibleGroups
      end
    end

    unless OpenStudio::EPModel::OutputTableMonthly.method_defined?(:getMonthlyVariableGroup)
      OpenStudio::EPModel::OutputTableMonthly.define_method(:getMonthlyVariableGroup) do |index|
        group = (index >= 0) ? extensibleGroups.to_a[index] : nil
        next EPModelCompatibility::OptionalFacade.new if group.nil?

        EPModelCompatibility::OptionalFacade.new(EPModelCompatibility::MonthlyVariableGroup.new(group.getString(0).get, group.getString(1).get))
      end
    end

    unless OpenStudio::EPModel::OutputTableMonthly.method_defined?(:addMonthlyVariableGroup)
      OpenStudio::EPModel::OutputTableMonthly.define_method(:addMonthlyVariableGroup) do |variable_or_meter_name, aggregation_type|
        EPModelCompatibility.push_extensible_group(self, [variable_or_meter_name, aggregation_type])
      end
    end

    # Like OpenStudio 3.x, skip duplicate keys.
    unless OpenStudio::EPModel::OutputDiagnostics.method_defined?(:addKey)
      OpenStudio::EPModel::OutputDiagnostics.define_method(:addKey) do |key|
        next true if extensibleGroups.any? { |group| group.getString(0).to_s.casecmp?(key) }

        EPModelCompatibility.push_extensible_group(self, [key])
      end
    end

    # --------------------------------------------------------------------------------------------------------------------
    # Model-level getters, cloning, and Model#addObjects
    # --------------------------------------------------------------------------------------------------------------------

    # EPModel SDK bug: these native Model#get<Class>s collection getters segfault when the model contains that class
    # (the two water-to-air cooling coils are precautionary); rebuild them from getObjectsByType plus the single-object getter.
    [:BoilerHotWater, :CoilCoolingDXMultiSpeed, :CoilCoolingDXSingleSpeed, :CoilCoolingWaterToAirHeatPumpEquationFit,
     :CoilCoolingWaterToAirHeatPumpVariableSpeedEquationFit, :CoilHeatingDXMultiSpeed, :CoilHeatingDXSingleSpeed,
     :CoilHeatingElectric, :CoilHeatingElectricMultiStage, :CoilHeatingGas, :CoilWaterHeatingDesuperheater,
     :ElectricLoadCenterDistribution, :ElectricLoadCenterStorageConverter, :GroundHeatExchangerVertical,
     :PumpVariableSpeed, :SolarCollectorFlatPlateWater, :SolarCollectorIntegralCollectorStorage].each do |class_name|
      model_class = OpenStudio::EPModel.const_get(class_name)
      single_getter = "get#{class_name}"
      OpenStudio::EPModel::Model.define_method("#{single_getter}s") do
        getObjectsByType(model_class.iddObjectType).map { |object| send(single_getter, object.handle).get }
      end
    end

    unless OpenStudio::EPModel::Model.method_defined?(:getModelObjects)
      OpenStudio::EPModel::Model.define_method(:getModelObjects) do
        objects
      end
    end

    # Model#objects returns untyped WorkspaceObjects, which bypass the GlobalVariable name/setName shims
    # (e.g., when prefix_object_names renames unit model objects), so return the typed objects instead.
    native_objects = OpenStudio::EPModel::Model.instance_method(:objects)
    OpenStudio::EPModel::Model.define_method(:objects) do |*args|
      global_variables = getEnergyManagementSystemGlobalVariables.to_h { |global_variable| [global_variable.handle.to_s, global_variable] }
      native_objects.bind(self).call(*args).map { |object| global_variables.fetch(object.handle.to_s, object) }
    end

    # Most EPModel classes inherit IdfObject#clone, which copies the object without adding it to the model (so casts such
    # as clone.to_ScheduleConstant fail). Like OpenStudio 3.12's ModelObject#clone(model), add the copy to the model and
    # return the typed object (via Model#get<Class>(handle)), with its process-local features. Classes with their own
    # clone (e.g., Loop, or the Space shim) are unaffected; IdfObject#clone(keep_handle) calls still go to the native method.
    native_model_object_clone = OpenStudio::EPModel::ModelObject.instance_method(:clone)
    OpenStudio::EPModel::ModelObject.define_method(:clone) do |*args|
      next native_model_object_clone.bind(self).call(*args) unless args.empty? || args[0].is_a?(OpenStudio::EPModel::Model)

      target_model = args[0] || model
      copy = EPModelCompatibility.clone_model_object(self, target_model)
      EPModelCompatibility::AdditionalProperties.copy_features(self, copy)
      getter = "get#{iddObject.type.valueName.delete('_')}"
      typed_copy = target_model.respond_to?(getter) ? target_model.send(getter, copy.handle) : nil
      (typed_copy.respond_to?(:is_initialized) && typed_copy.is_initialized) ? typed_copy.get : copy
    end

    # Rename-tracked EMS name fields: object type => [handle table, name field].
    tracked_ems_name_fields = { 'EnergyManagementSystem:Actuator' => [ActuatedComponentHandles, 'Actuated Component Unique Name'],
                                'EnergyManagementSystem:TrendVariable' => [TrendVariableEMSObjectHandles, 'EMS Variable Name'],
                                'EnergyManagementSystem:OutputVariable' => [OutputVariableProgramHandles, 'EMS Program or Subroutine Name'] }

    # Surfaces hold a provisional Roof/Ceiling type (see the Surface#setSurfaceType shim) until the boundary condition is
    # final, so re-derive it before addObjects copies them (e.g., when merge_unit_models combines unit models). Also
    # refresh rename-tracked names, and carry process-local state over to the copies, which get new handles.
    native_add_objects = OpenStudio::EPModel::Model.instance_method(:addObjects)
    OpenStudio::EPModel::Model.define_method(:addObjects) do |objects, *args|
      objects.each do |object|
        object_type = object.iddObject.name
        if tracked_ems_name_fields.key?(object_type)
          handles, field_name = tracked_ems_name_fields[object_type]
          referenced_handle = handles[object.handle.to_s]
          referenced = referenced_handle.nil? ? nil : object.workspace.getObject(OpenStudio.toUUID(referenced_handle))
          next unless referenced&.is_initialized

          referenced = referenced.get
          # Global variable names are their first ERL variable name, not the object name.
          is_global_variable = referenced.iddObject.name == 'EnergyManagementSystem:GlobalVariable'
          referenced_name = is_global_variable ? referenced.extensibleGroups.first.getString(0).to_s : referenced.nameString
          object.setString(object.iddObject.getFieldIndex(field_name).get, referenced_name)
          next
        end

        case object_type
        when 'BuildingSurface:Detailed' then EPModelCompatibility.normalize_surface_type(object)
        when 'OutdoorAir:NodeList'
          node_handles = EPModelCompatibility::OutdoorAirNodeListNodeHandles[object.handle.to_s]
          next if node_handles.nil?

          groups = object.extensibleGroups
          node_handles.each do |i, node_handle|
            node = object.workspace.getObject(OpenStudio.toUUID(node_handle))
            next unless node.is_initialized && i < groups.size

            groups[i].setString(0, node.get.nameString)
          end
        end
      end
      added_objects = native_add_objects.bind(self).call(objects, *args)
      if added_objects.size == objects.size
        new_handles = {}
        objects.zip(added_objects) do |from, to|
          EPModelCompatibility::AdditionalProperties.copy_features(from, to)
          transformation = EPModelCompatibility::SpaceTransformations[from.handle.to_s]
          EPModelCompatibility.set_space_transformation(to, transformation) unless transformation.nil?
          new_handles[from.handle.to_s] = to.handle.to_s
        end
        # Space shading groups (e.g., window overhangs) must follow the copied space so that its transformation is applied.
        EPModelCompatibility::ShadingGroupSpaceHandles.transform_values! { |space_handle| new_handles.fetch(space_handle, space_handle) }
      end
      added_objects
    end

    # --------------------------------------------------------------------------------------------------------------------
    # Direct IDF export normalization
    # --------------------------------------------------------------------------------------------------------------------

    def self.normalize_workspace(workspace, model)
      add_global_geometry_rules(workspace)
      add_output_sqlite(workspace)
      add_output_table_defaults(workspace)
      normalize_surface_types(workspace)
      declare_ems_output_globals(workspace)
      repair_demand_branch_endpoints(workspace)
      normalize_boiler_load_distribution(workspace)
      add_ground_heat_exchanger_plant_schemes(workspace, model)
      add_default_heating_plant_schemes(workspace, model)
      normalize_preheat_tank_outlets(workspace)
      normalize_wrapped_hpwh_plant_references(workspace)
      add_water_heater_outdoor_air_nodes(workspace)
      sort_electric_load_centers(workspace)
    end

    def self.add_global_geometry_rules(workspace)
      geometry_rules_type = OpenStudio::IddObjectType.new('GlobalGeometryRules')
      return unless workspace.getObjectsByType(geometry_rules_type).empty?

      geometry_rules = OpenStudio::IdfObject.new(geometry_rules_type)
      { 'Starting Vertex Position' => 'UpperLeftCorner',
        'Vertex Entry Direction' => 'Counterclockwise',
        'Coordinate System' => 'Relative',
        'Daylighting Reference Point Coordinate System' => 'Relative',
        'Rectangular Surface Coordinate System' => 'Relative' }.each do |field_name, value|
        field_index = geometry_rules.iddObject.getFieldIndex(field_name)
        geometry_rules.setString(field_index.get, value) if field_index.is_initialized
      end
      workspace.addObject(geometry_rules)
    end

    # The legacy ForwardTranslator adds Output:SQLite when OutputControl:Files requests SQLite output;
    # without it, EnergyPlus writes an empty eplusout.sql.
    def self.add_output_sqlite(workspace)
      sqlite_type = OpenStudio::IddObjectType.new('Output:SQLite')
      return unless workspace.getObjectsByType(sqlite_type).empty?

      control_files = workspace.getObjectsByType(OpenStudio::IddObjectType.new('OutputControl:Files')).first
      return if control_files.nil?

      field_index = control_files.iddObject.getFieldIndex('Output SQLite')
      return unless field_index.is_initialized && control_files.getString(field_index.get).to_s.casecmp('Yes').zero?

      sqlite = OpenStudio::IdfObject.new(sqlite_type)
      sqlite.setString(sqlite.iddObject.getFieldIndex('Option Type').get, 'SimpleAndTabular')
      workspace.addObject(sqlite)
    end

    # The legacy ForwardTranslator adds AllSummary tabular reports and HTML table style by default.
    def self.add_output_table_defaults(workspace)
      summary_type = OpenStudio::IddObjectType.new('Output:Table:SummaryReports')
      if workspace.getObjectsByType(summary_type).empty?
        summary = OpenStudio::IdfObject.new(summary_type)
        summary.setString(0, 'AllSummary')
        workspace.addObject(summary)
      end

      style_type = OpenStudio::IddObjectType.new('OutputControl:Table:Style')
      return unless workspace.getObjectsByType(style_type).empty?

      style = OpenStudio::IdfObject.new(style_type)
      style.setString(style.iddObject.getFieldIndex('Column Separator').get, 'HTML')
      workspace.addObject(style)
    end

    def self.normalize_surface_types(workspace)
      surface_type = OpenStudio::IddObjectType.new('BuildingSurface_Detailed')
      workspace.getObjectsByType(surface_type).each { |surface| normalize_surface_type(surface) }
    end

    # Maps the legacy OpenStudio RoofCeiling surface type to EnergyPlus Roof or Ceiling based on the boundary
    # condition, like the legacy ForwardTranslator. EPModel Roof/Ceiling types (which the Surface#surfaceType shim
    # reports as RoofCeiling) are re-derived the same way.
    def self.normalize_surface_type(surface)
      ground_boundary_conditions = ['Ground', 'GroundFCfactorMethod', 'GroundSlabPreprocessorAverage',
                                    'GroundSlabPreprocessorCore', 'GroundSlabPreprocessorPerimeter',
                                    'GroundBasementPreprocessorAverageWall', 'GroundBasementPreprocessorAverageFloor',
                                    'GroundBasementPreprocessorUpperWall', 'GroundBasementPreprocessorLowerWall', 'Foundation']
      surface_type_index = surface.iddObject.getFieldIndex('Surface Type')
      boundary_condition_index = surface.iddObject.getFieldIndex('Outside Boundary Condition')
      return unless surface_type_index.is_initialized && boundary_condition_index.is_initialized
      return unless ['RoofCeiling', 'Roof', 'Ceiling'].include?(surface.getString(surface_type_index.get).to_s)

      boundary_condition = surface.getString(boundary_condition_index.get).to_s
      is_envelope = boundary_condition.casecmp('Outdoors').zero? || ground_boundary_conditions.include?(boundary_condition)
      surface.setString(surface_type_index.get, is_envelope ? 'Roof' : 'Ceiling')
    end

    def self.declare_ems_output_globals(workspace)
      ems_global_type = OpenStudio::IddObjectType.new('EnergyManagementSystem_GlobalVariable')
      existing_ems_globals = workspace.getObjectsByType(ems_global_type).flat_map do |global_variable|
        global_variable.extensibleGroups.filter_map do |group|
          variable_name = group.getString(0)
          variable_name.get if variable_name.is_initialized
        end
      end
      ems_actuator_type = OpenStudio::IddObjectType.new('EnergyManagementSystem_Actuator')
      existing_ems_variables = existing_ems_globals + workspace.getObjectsByType(ems_actuator_type).filter_map do |actuator|
        name_index = actuator.iddObject.getFieldIndex('Name')
        next unless name_index.is_initialized

        name = actuator.getString(name_index.get)
        name.get if name.is_initialized
      end
      ems_output_type = OpenStudio::IddObjectType.new('EnergyManagementSystem_OutputVariable')
      workspace.getObjectsByType(ems_output_type).each do |output_variable|
        variable_index = output_variable.iddObject.getFieldIndex('EMS Variable Name')
        next unless variable_index.is_initialized

        variable_name = output_variable.getString(variable_index.get)
        next unless variable_name.is_initialized
        next if existing_ems_variables.any? { |existing_name| existing_name.casecmp(variable_name.get).zero? }

        global_variable = OpenStudio::IdfObject.new(ems_global_type)
        push_extensible_group(global_variable, [variable_name.get])
        workspace.addObject(global_variable)
        existing_ems_variables << variable_name.get
      end
    end

    def self.repair_demand_branch_endpoints(workspace)
      plant_loop_type = OpenStudio::IddObjectType.new('PlantLoop')
      branch_list_type = OpenStudio::IddObjectType.new('BranchList')
      branch_type = OpenStudio::IddObjectType.new('Branch')
      pipe_type = OpenStudio::IddObjectType.new('Pipe_Adiabatic')
      workspace.getObjectsByType(plant_loop_type).each do |plant_loop|
        branch_list_index = plant_loop.iddObject.getFieldIndex('Demand Side Branch List Name')
        inlet_node_index = plant_loop.iddObject.getFieldIndex('Demand Side Inlet Node Name')
        outlet_node_index = plant_loop.iddObject.getFieldIndex('Demand Side Outlet Node Name')
        next unless branch_list_index.is_initialized && inlet_node_index.is_initialized && outlet_node_index.is_initialized

        branch_list_name = plant_loop.getString(branch_list_index.get)
        inlet_node_name = plant_loop.getString(inlet_node_index.get)
        outlet_node_name = plant_loop.getString(outlet_node_index.get)
        next unless branch_list_name.is_initialized && inlet_node_name.is_initialized && outlet_node_name.is_initialized

        branch_list = workspace.getObjectByTypeAndName(branch_list_type, branch_list_name.get)
        next unless branch_list.is_initialized

        branch_names = branch_list.get.extensibleGroups.filter_map do |group|
          branch_name = group.getString(0)
          branch_name.get if branch_name.is_initialized
        end
        next if branch_names.length < 2

        loop_name = plant_loop.name.to_s
        [
          [branch_names.first, "#{loop_name} Demand Inlet Pipe", inlet_node_name.get, "#{loop_name} Demand Inlet Pipe Node"],
          [branch_names.last, "#{loop_name} Demand Outlet Pipe", "#{loop_name} Demand Outlet Pipe Node", outlet_node_name.get]
        ].each do |branch_name, pipe_name, pipe_inlet_node_name, pipe_outlet_node_name|
          branch = workspace.getObjectByTypeAndName(branch_type, branch_name)
          next unless branch.is_initialized
          next unless branch.get.numExtensibleGroups == 0

          pipe = OpenStudio::IdfObject.new(pipe_type)
          pipe.setName(pipe_name)
          pipe_inlet_index = pipe.iddObject.getFieldIndex('Inlet Node Name')
          pipe_outlet_index = pipe.iddObject.getFieldIndex('Outlet Node Name')
          next unless pipe_inlet_index.is_initialized && pipe_outlet_index.is_initialized
          next unless pipe.setString(pipe_inlet_index.get, pipe_inlet_node_name)
          next unless pipe.setString(pipe_outlet_index.get, pipe_outlet_node_name)
          next unless workspace.addObject(pipe).is_initialized

          push_extensible_group(branch.get, [pipe.iddObject.name.to_s, pipe_name, pipe_inlet_node_name, pipe_outlet_node_name])
        end
      end
    end

    def self.plant_branch_component_types(workspace, plant_loop, branch_list_field)
      branch_list_name = plant_loop.getString(plant_loop.iddObject.getFieldIndex(branch_list_field).get)
      return [] unless branch_list_name.is_initialized

      branch_list = workspace.getObjectByTypeAndName('BranchList'.to_IddObjectType, branch_list_name.get).get
      branch_list.extensibleGroups.flat_map do |group|
        branch_name = group.getString(0).get
        branch = workspace.getObjectByTypeAndName('Branch'.to_IddObjectType, branch_name).get
        branch.extensibleGroups.map { |component| component.getString(0).get.downcase }
      end
    end

    def self.normalize_boiler_load_distribution(workspace)
      space_heating_types = ['coil:heating:water', 'zonehvac:baseboard:convective:water']
      workspace.getObjectsByType('PlantLoop'.to_IddObjectType).each do |plant_loop|
        scheme_index = plant_loop.iddObject.getFieldIndex('Load Distribution Scheme').get
        next unless plant_loop.getString(scheme_index, false).to_s.strip.empty?
        next unless plant_branch_component_types(workspace, plant_loop, 'Plant Side Branch List Name').include?('boiler:hotwater')
        next unless plant_branch_component_types(workspace, plant_loop, 'Demand Side Branch List Name').intersect?(space_heating_types)

        unless plant_loop.setString(scheme_index, 'Optimal')
          fail "Could not set the load distribution scheme for '#{plant_loop.name}'."
        end
      end
    end

    def self.add_ground_heat_exchanger_plant_schemes(workspace, model)
      schemes_type = OpenStudio::IddObjectType.new('PlantEquipmentOperationSchemes')
      system_type = OpenStudio::IddObjectType.new('GroundHeatExchanger_System')
      list_type = OpenStudio::IddObjectType.new('PlantEquipmentList')
      operation_type = OpenStudio::IddObjectType.new('PlantEquipmentOperation_Uncontrolled')
      model.getPlantLoops.each do |plant_loop|
        exchangers = plant_loop.supplyComponents.select { |component| component.iddObject.name.to_s == 'GroundHeatExchanger:ResponseFactors' }
        next if exchangers.empty?

        scheme_index = plant_loop.iddObject.getFieldIndex('Plant Equipment Operation Scheme Name')
        raise "Missing operation scheme field on '#{plant_loop.name}'." unless scheme_index.is_initialized

        scheme_name = plant_loop.getString(scheme_index.get)
        raise "Missing operation scheme on '#{plant_loop.name}'." unless scheme_name.is_initialized

        scheme = workspace.getObjectByTypeAndName(schemes_type, scheme_name.get)
        raise "Could not find operation scheme '#{scheme_name.get}'." unless scheme.is_initialized
        next unless scheme.get.numExtensibleGroups == 0

        schedule = workspace.getObjectByTypeAndName('Schedule_Constant'.to_IddObjectType, 'Always On Discrete')
        raise 'Could not find Always On Discrete schedule.' unless schedule.is_initialized

        list = OpenStudio::IdfObject.new(list_type)
        list.setName("#{plant_loop.name} Uncontrolled Equipment List")
        exchangers.each do |exchanger|
          system = workspace.getObjectsByType(system_type).find do |candidate|
            index = candidate.iddObject.getFieldIndex('GHE:Vertical:ResponseFactors Object Name')
            next false unless index.is_initialized

            name = candidate.getString(index.get)
            name.is_initialized && name.get.casecmp(exchanger.name.to_s).zero?
          end
          raise "Could not find system for ground heat exchanger '#{exchanger.name}'." if system.nil?

          unless push_extensible_group(list, [system.iddObject.name.to_s, system.name.to_s])
            raise "Could not add ground heat exchanger '#{exchanger.name}' to equipment list."
          end
        end
        raise "Could not add equipment list '#{list.name}'." unless workspace.addObject(list).is_initialized

        operation = OpenStudio::IdfObject.new(operation_type)
        operation.setName("#{plant_loop.name} Uncontrolled Operation Scheme")
        list_index = operation.iddObject.getFieldIndex('Equipment List Name')
        raise "Could not set equipment list for '#{operation.name}'." unless list_index.is_initialized && operation.setString(list_index.get, list.name.to_s)
        raise "Could not add operation '#{operation.name}'." unless workspace.addObject(operation).is_initialized

        unless push_extensible_group(scheme.get, [operation.iddObject.name.to_s, operation.name.to_s, schedule.get.name.to_s])
          raise "Could not set operation scheme for '#{plant_loop.name}'."
        end
      end
    end

    def self.add_default_heating_plant_schemes(workspace, model)
      operation_scheme_type = OpenStudio::IddObjectType.new('PlantEquipmentOperationSchemes')
      heating_operation_type = OpenStudio::IddObjectType.new('PlantEquipmentOperation_HeatingLoad')
      equipment_list_type = OpenStudio::IddObjectType.new('PlantEquipmentList')
      always_on_schedule_type = OpenStudio::IddObjectType.new('Schedule_Constant')
      always_on_schedule = workspace.getObjectByTypeAndName(always_on_schedule_type, 'Always On Discrete')
      model.getPlantLoops.each do |plant_loop|
        scheme_field_index = plant_loop.iddObject.getFieldIndex('Plant Equipment Operation Scheme Name')
        next unless scheme_field_index.is_initialized

        scheme_name = plant_loop.getString(scheme_field_index.get)
        next unless scheme_name.is_initialized

        scheme = workspace.getObjectByTypeAndName(operation_scheme_type, scheme_name.get)
        next unless scheme.is_initialized

        operation_names = scheme.get.extensibleGroups.map { |group| group.getString(1).to_s }
        operation_name = "#{plant_loop.name} Heating Operation Scheme"
        next if operation_names.include?(operation_name)
        next unless operation_names.empty? || operation_names.include?("#{plant_loop.name} Uncontrolled Operation Scheme")

        heating_components = plant_loop.supplyComponents.filter_map do |component|
          component_type = component.iddObject.name.to_s
          next if component_type == 'Node' || component_type.start_with?('Connector:', 'Pump:', 'Pipe:')
          next if component_type == 'GroundHeatExchanger:ResponseFactors'

          hvac_component = component.to_HVACComponent
          next unless hvac_component.is_initialized
          next unless hvac_component.get.componentType.to_s.start_with?('Heating')

          component
        end
        next if heating_components.empty?
        next unless always_on_schedule.is_initialized

        equipment_list_name = "#{plant_loop.name} Heating Equipment List"

        equipment_list = OpenStudio::IdfObject.new(equipment_list_type)
        equipment_list.setName(equipment_list_name)
        heating_components.each { |component| push_extensible_group(equipment_list, [component.iddObject.name.to_s, component.name.to_s]) }
        workspace.addObject(equipment_list)

        operation = OpenStudio::IdfObject.new(heating_operation_type)
        operation.setName(operation_name)
        push_extensible_group(operation, [0.0, 1.0e9, equipment_list_name])
        workspace.addObject(operation)

        push_extensible_group(scheme.get, [operation.iddObject.name.to_s, operation_name, always_on_schedule.get.name.to_s])
      end
    end

    # Preheat tanks (desuperheater or solar storage tanks) with the main tank inserted downstream on their use-side branch.
    def self.normalize_preheat_tank_outlets(workspace)
      tank_types = ['waterheater:mixed', 'waterheater:stratified']
      workspace.getObjectsByType('Branch'.to_IddObjectType).each do |branch|
        branch.extensibleGroups.each_cons(2) do |upstream, downstream|
          next unless tank_types.include?(upstream.getString(0).to_s.downcase)
          next unless tank_types.include?(downstream.getString(0).to_s.downcase)

          upstream_entry = upstream.to_WorkspaceExtensibleGroup.get
          tank = upstream_entry.getTarget(1)
          inlet_node = upstream_entry.getTarget(2)
          next unless tank.is_initialized && inlet_node.is_initialized

          tank = tank.get
          use_inlet = tank.getTarget(tank.iddObject.getFieldIndex('Use Side Inlet Node Name').get)
          next unless use_inlet.is_initialized && use_inlet.get.handle == inlet_node.get.handle

          # Inserting the main tank updates the branch outlet but not the preheat tank.
          outlet_index = tank.iddObject.getFieldIndex('Use Side Outlet Node Name').get
          outlet_node = upstream.to_WorkspaceExtensibleGroup.get.getTarget(3).get
          unless tank.setPointer(outlet_index, outlet_node.handle)
            fail "Could not update the use-side outlet for '#{tank.name}'."
          end
        end
      end
    end

    def self.normalize_wrapped_hpwh_plant_references(workspace)
      hpwh_type = 'WaterHeater:HeatPump:WrappedCondenser'
      tank_type = 'WaterHeater:Stratified'
      wrappers_by_tank = {}
      workspace.getObjectsByType(hpwh_type.to_IddObjectType).each do |hpwh|
        tank_name = hpwh.getString(hpwh.iddObject.getFieldIndex('Tank Name').get).get
        wrappers_by_tank[tank_name.downcase] = hpwh.name.to_s

        # The wrapper's tank use-side nodes don't follow the tank when it's moved downstream of a preheat
        # (e.g., solar storage) tank; EnergyPlus requires them to match the tank's.
        tank = workspace.getObjectByTypeAndName(tank_type.to_IddObjectType, tank_name)
        next unless tank.is_initialized

        ['Inlet', 'Outlet'].each do |side|
          tank_node = tank.get.getTarget(tank.get.iddObject.getFieldIndex("Use Side #{side} Node Name").get)
          next unless tank_node.is_initialized

          unless hpwh.setPointer(hpwh.iddObject.getFieldIndex("Tank Use Side #{side} Node Name").get, tank_node.get.handle)
            raise "Could not update the tank use-side #{side.downcase} node for '#{hpwh.name}'."
          end
        end
      end
      return if wrappers_by_tank.empty?

      # The model connects the tank to the loop, but EnergyPlus dispatches the wrapper.
      ['Branch', 'PlantEquipmentList'].each do |object_type|
        workspace.getObjectsByType(object_type.to_IddObjectType).each do |object|
          object.extensibleGroups.each do |group|
            component_type = group.getString(0)
            component_name = group.getString(1)
            next unless component_type.is_initialized && component_type.get.casecmp(tank_type).zero?
            next unless component_name.is_initialized

            wrapper_name = wrappers_by_tank[component_name.get.downcase]
            next if wrapper_name.nil?

            unless group.setString(0, hpwh_type) && group.setString(1, wrapper_name)
              raise "Could not substitute wrapped heat pump water heater '#{wrapper_name}' in '#{object.name}'."
            end
          end
        end
      end
    end

    # Like the legacy ForwardTranslator, declares an outdoor air node for WaterHeater:Mixed objects whose ambient
    # temperature indicator is Outdoors; EnergyPlus requires the node.
    def self.add_water_heater_outdoor_air_nodes(workspace)
      workspace.getObjectsByType('WaterHeater:Mixed'.to_IddObjectType).each do |water_heater|
        indicator_index = water_heater.iddObject.getFieldIndex('Ambient Temperature Indicator').get
        node_index = water_heater.iddObject.getFieldIndex('Ambient Temperature Outdoor Air Node Name').get
        next unless water_heater.getString(indicator_index).to_s.casecmp('Outdoors').zero?
        next unless water_heater.getString(node_index).to_s.empty?

        node_name = "#{water_heater.nameString} Ambient Temp OA Node"
        node_list = OpenStudio::IdfObject.new('OutdoorAir:NodeList'.to_IddObjectType)
        node_list.setString(0, node_name)
        workspace.addObject(node_list)
        water_heater.setString(node_index, node_name)
      end
    end

    # EnergyPlus dispatches load centers in input order, which matters when a battery tracks facility demand (e.g., a
    # PV load center with storage after generator load centers). Like the legacy ForwardTranslator, which writes each
    # object type sorted by name, reorder them by name; EPModel writes them in creation order.
    def self.sort_electric_load_centers(workspace)
      load_centers = workspace.getObjectsByType('ElectricLoadCenter:Distribution'.to_IddObjectType).to_a
      names = load_centers.map { |load_center| load_center.nameString.downcase }
      return if names == names.sort

      copies = load_centers.sort_by { |load_center| load_center.nameString.downcase }.map(&:idfObject)
      workspace.removeObjects(load_centers.map(&:handle))
      raise 'Could not reorder ElectricLoadCenter:Distribution objects.' unless workspace.addObjects(copies).size == copies.size
    end

    def self.workspace_field_string(object, field_name)
      field_index = object.iddObject.getFieldIndex(field_name)
      return unless field_index.is_initialized

      value = object.getString(field_index.get)
      value.is_initialized ? value.get : nil
    end

    def self.remove_unused_schedule_constants(workspace)
      ems_schedule_names = []
      {
        'EnergyManagementSystem:Sensor' => 'Output:Variable or Output:Meter Index Key Name',
        'EnergyManagementSystem:Actuator' => 'Actuated Component Unique Name'
      }.each do |object_type, field_name|
        workspace.getObjectsByType(object_type.to_IddObjectType).each do |object|
          schedule_name = workspace_field_string(object, field_name)
          ems_schedule_names << schedule_name.downcase unless schedule_name.nil?
        end
      end

      workspace.getObjectsByType('Schedule_Constant'.to_IddObjectType).each do |schedule|
        schedule_name = workspace_field_string(schedule, 'Name')
        next unless schedule.sources.empty?
        next if schedule_name.nil?
        next if ems_schedule_names.include?(schedule_name.downcase)

        raise "Could not remove unused Schedule:Constant '#{schedule_name}'." unless schedule.remove
      end
    end
  end
end
