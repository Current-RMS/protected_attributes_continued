module ActiveRecord
  module MassAssignmentSecurity
    module NestedAttributes
      extend ActiveSupport::Concern

      module ClassMethods

        REJECT_ALL_BLANK_PROC = proc { |attributes| attributes.all? { |key, value| key == '_destroy' || value.blank? } }

        def accepts_nested_attributes_for(*attr_names)
          options = { :allow_destroy => false, :update_only => false }
          options.update(attr_names.extract_options!)
          options.assert_valid_keys(:allow_destroy, :reject_if, :limit, :update_only)
          options[:reject_if] = REJECT_ALL_BLANK_PROC if options[:reject_if] == :all_blank

          attr_names.each do |association_name|
            if reflection = reflect_on_association(association_name)
              reflection.autosave = true
              add_autosave_association_callbacks(reflection)

              nested_attributes_options = self.nested_attributes_options.dup
              nested_attributes_options[association_name.to_sym] = options
              self.nested_attributes_options = nested_attributes_options

              type = (reflection.collection? ? :collection : :one_to_one)

              # def pirate_attributes=(attributes)
              #   assign_nested_attributes_for_one_to_one_association(:pirate, attributes, mass_assignment_options)
              # end
              if ActiveRecord.gem_version >= Gem::Version.new("8.1")
                generated_association_methods.module_eval <<-eoruby, __FILE__, __LINE__ + 1
                  if method_defined?(:#{association_name}_attributes=)
                    remove_method(:#{association_name}_attributes=)
                  end
                  def #{association_name}_attributes=(attributes)
                    association = association(:#{association_name})
                    deprecated_associations_api_guard(association, __method__)
                    assign_nested_attributes_for_#{type}_association(:#{association_name}, attributes, mass_assignment_options)
                  end
                eoruby
              else
                generated_association_methods.module_eval <<-eoruby, __FILE__, __LINE__ + 1
                  if method_defined?(:#{association_name}_attributes=)
                    remove_method(:#{association_name}_attributes=)
                  end
                  def #{association_name}_attributes=(attributes)
                    assign_nested_attributes_for_#{type}_association(:#{association_name}, attributes, mass_assignment_options)
                  end
                eoruby
              end
            else
              raise ArgumentError, "No association found for name `#{association_name}'. Has it been defined yet?"
            end
          end
        end
      end

      private

      UNASSIGNABLE_KEYS = %w( id _destroy )

      def assign_nested_attributes_for_one_to_one_association(association_name, attributes, assignment_opts = {})
        options = self.nested_attributes_options[association_name]

        if attributes.class.name == 'ActionController::Parameters'
          attributes = attributes.to_unsafe_h
        elsif !attributes.is_a?(Hash) && !attributes.is_a?(Array)
          raise ArgumentError, "ActionController::Parameters or Hash or Array expected, got #{attributes.class.name} (#{attributes.inspect})"
        end

        attributes = attributes.with_indifferent_access

        if (options[:update_only] || !attributes['id'].blank?) && (record = send(association_name)) && (options[:update_only] || record.id.to_s == attributes['id'].to_s)
          assign_to_or_mark_for_destruction(record, attributes, options[:allow_destroy], assignment_opts) unless call_reject_if(association_name, attributes)

        elsif attributes['id'].present? && !assignment_opts[:without_protection]
          raise_nested_attributes_record_not_found!(association_name, attributes['id'])

        elsif !reject_new_record?(association_name, attributes)
          method = "build_#{association_name}"
          if respond_to?(method)
            send(method, attributes.except(*unassignable_keys(assignment_opts)), assignment_opts)
          else
            raise ArgumentError, "Cannot build association `#{association_name}'. Are you trying to build a polymorphic one-to-one association?"
          end
        end
      end

      def assign_nested_attributes_for_collection_association(association_name, attributes_collection, assignment_opts = {})
        options = self.nested_attributes_options[association_name]

        if attributes_collection.class.name == 'ActionController::Parameters'
          attributes_collection = attributes_collection.to_unsafe_h
        elsif !attributes_collection.is_a?(Hash) && !attributes_collection.is_a?(Array)
          raise ArgumentError, "ActionController::Parameters or Hash or Array expected, got #{attributes_collection.class.name} (#{attributes_collection.inspect})"
        end

        if ActiveRecord.gem_version < Gem::Version.new("8.1")
          check_record_limit!(options[:limit], attributes_collection)
        end

        if attributes_collection.is_a? Hash
          keys = attributes_collection.keys
          attributes_collection = if keys.include?('id') || keys.include?(:id)
            [attributes_collection]
          else
            attributes_collection.values
          end
        end

        if ActiveRecord.gem_version >= Gem::Version.new("8.1")
          check_record_limit!(options[:limit], attributes_collection)
        end

        association = association(association_name)

        existing_records = if association.loaded?
          association.target
        else
          attribute_ids = attributes_collection.filter_map { |a| a['id'] || a[:id] }
          attribute_ids.empty? ? [] : association.scope.where(association.klass.primary_key => attribute_ids)
        end

        records = attributes_collection.map do |attributes|
          if attributes.class.name == 'ActionController::Parameters'
            attributes = attributes.to_unsafe_h
          elsif !attributes.is_a?(Hash) && !attributes.is_a?(Array)
            raise ArgumentError, "ActionController::Parameters or Hash or Array expected, got #{attributes.class.name} (#{attributes.inspect})"
          end

          attributes = attributes.with_indifferent_access

          if attributes['id'].blank?
            unless reject_new_record?(association_name, attributes)
              association.build(attributes.except(*unassignable_keys(assignment_opts)), assignment_opts)
            end
          elsif existing_record = _find_nested_record_by_id(association.klass, existing_records, attributes['id'])
            unless call_reject_if(association_name, attributes)
              # Make sure we are operating on the actual object which is in the association's
              # proxy_target array (either by finding it, or adding it if not found)
              # Take into account that the proxy_target may have changed due to callbacks
              target_record = _find_nested_record_by_id(association.klass, association.target, attributes['id'])

              if target_record
                existing_record = target_record
              else
                association.add_to_target(existing_record, skip_callbacks: true)
              end

              assign_to_or_mark_for_destruction(existing_record, attributes, options[:allow_destroy], assignment_opts)
              existing_record
            end
          elsif assignment_opts[:without_protection]
            association.build(attributes.except(*unassignable_keys(assignment_opts)), assignment_opts)
          else
            raise_nested_attributes_record_not_found!(association_name, attributes['id'])
          end
        end

        association.nested_attributes_target = records
      end

      if ActiveRecord.gem_version >= Gem::Version.new("8.0")
        def _find_nested_record_by_id(klass, records, id)
          find_record_by_id(klass, records, id)
        end
      else
        def _find_nested_record_by_id(_klass, records, id)
          find_record_by_id(records, id)
        end
      end

      def assign_to_or_mark_for_destruction(record, attributes, allow_destroy, assignment_opts)
        record.assign_attributes(attributes.except(*unassignable_keys(assignment_opts)), assignment_opts)
        record.mark_for_destruction if has_destroy_flag?(attributes) && allow_destroy
      end

      def unassignable_keys(assignment_opts)
        assignment_opts[:without_protection] ? UNASSIGNABLE_KEYS - %w[id] : UNASSIGNABLE_KEYS
      end
    end
  end
end
