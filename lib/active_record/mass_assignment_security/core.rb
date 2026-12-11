module ActiveRecord
  module MassAssignmentSecurity
    module Core

      def initialize(attributes = nil, options = {})
        @new_record = true
        @attributes = self.class._default_attributes.deep_dup

        init_internals
        initialize_internals_callback

        # +options+ argument is only needed to make protected_attributes gem easier to hook.
        # Avoid defining a private #init_attributes(attributes, options) helper here because
        # Rails 8.0+ defines ActiveRecord::Core#init_attributes(_) with arity 1 for #initialize_dup.
        assign_attributes(attributes, options) if attributes

        yield self if block_given?
        _run_initialize_callbacks
      end

      private

      def init_internals
        super
        @mass_assignment_options = nil
      end

    end
  end
end
