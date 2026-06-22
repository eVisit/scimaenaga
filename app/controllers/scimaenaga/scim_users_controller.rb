# frozen_string_literal: true

module Scimaenaga
  class ScimUsersController < Scimaenaga::ApplicationController

    def index
      if params[:filter].present?
        query = Scimaenaga::ScimQueryParser.new(
          params[:filter], Scimaenaga.config.queryable_user_attributes
        )

        users = scim_users_list_scope
                .where(
                  "#{Scimaenaga.config.scim_users_scope}.#{Scimaenaga.config.scim_users_model
              .connection.quote_column_name(query.attribute)} #{query.operator} ?",
                  query.parameter
                )
                .order(Scimaenaga.config.scim_users_list_order)
      else
        users = scim_users_list_scope
                .order(Scimaenaga.config.scim_users_list_order)
      end

      counts = ScimCount.new(
        start_index: params[:startIndex],
        limit: params[:count],
        total: users.count
      )

      json_scim_response(object: users, counts: counts)
    end

    def create
      if Scimaenaga.config.scim_user_prevent_update_on_create
        user = @company
               .public_send(Scimaenaga.config.scim_users_scope)
               .create!(permitted_user_params)
      else
        username_key = Scimaenaga.config.queryable_user_attributes[:userName]
        user = resolve_scim_user(username: permitted_user_params[username_key])

        assert_scim_matchable!(user)

        ActiveRecord::Base.transaction do
          is_new_user = (user.present?) ? false : true
          if is_new_user
            user = User.create!(permitted_user_params)
          else
            user.update!(permitted_user_params)
          end

          update_or_create_associations(user)

          # optional after_create callback for scim
          if is_new_user && user.respond_to?(:scim_after_create)
            scim_user_data = params['scim_user']&.to_unsafe_h&.deep_symbolize_keys || {}
            scim_user_data[:company_id] = @company.id

            user.scim_after_create(scim_user_data)
          end
        end
      end

      json_scim_response(object: user, status: :created)
    end

    def show
      user = resolve_scim_user(id: params[:id])
      raise ActiveRecord::RecordNotFound unless user

      assert_scim_matchable!(user)

      json_scim_response(object: user)
    end

    def put_update
      user = resolve_scim_user(id: params[:id])
      raise ActiveRecord::RecordNotFound unless user

      assert_scim_matchable!(user)

      ActiveRecord::Base.transaction do
        user.update!(permitted_user_params)
        update_or_create_associations(user)
      end

      json_scim_response(object: user)
    end

    def patch_update
      user = resolve_scim_user(id: params[:id])
      raise ActiveRecord::RecordNotFound unless user

      assert_scim_matchable!(user)

      patch = ScimPatch.new(params, :user)
      ActiveRecord::Base.transaction do
        patch.save(user)
        patch_associations(user, patch.operations)
      end

      json_scim_response(object: user)
    end

    def destroy
      unless Scimaenaga.config.user_destroy_method
        raise Scimaenaga::ExceptionHandler::InvalidConfiguration
      end

      user = resolve_scim_user(id: params[:id])
      raise ActiveRecord::RecordNotFound unless user

      assert_scim_matchable!(user)

      begin
        user.public_send(Scimaenaga.config.user_destroy_method)
      rescue NoMethodError => e
        raise Scimaenaga::ExceptionHandler::InvalidConfiguration, e.message
      rescue ActiveRecord::RecordNotDestroyed => e
        raise Scimaenaga::ExceptionHandler::InvalidRequest, e.message
      rescue StandardError => e
        raise Scimaenaga::ExceptionHandler::UnexpectedError, e.message
      end

      head :no_content
    end

    private

      # Base relation used when listing/filtering users. When the user model
      # defines a `scim_listable` scope, it is applied so the host app can hide
      # records (e.g. patient accounts) from SCIM discovery. Gem stays generic:
      # the scope is only merged when the model opts in by defining it.
      def scim_users_list_scope
        relation = @company.public_send(Scimaenaga.config.scim_users_scope)
        model = Scimaenaga.config.scim_users_model
        return relation unless model.respond_to?(:scim_listable)

        relation.merge(model.scim_listable)
      end

      # Lets the host app reject matching/operating on an existing record by
      # raising from `scim_assert_matchable!` (e.g. to refuse provisioning over
      # a patient account). No-op when the model does not define the hook, so
      # the gem remains application-agnostic.
      def assert_scim_matchable!(user)
        return if user.blank?
        return unless user.respond_to?(:scim_assert_matchable!)

        user.scim_assert_matchable!
      end

      # Resolves the user targeted by a SCIM request (by id, or by userName on
      # create). Delegates to the model's `scim_resolve` hook when defined so the
      # host app can broaden matching beyond the default company scope (e.g. find
      # members whose practices are canceled, or re-adopt an orphaned user) while
      # still rejecting users that belong to other tenants. Falls back to the
      # legacy scoped lookup when the model does not opt in. Returns nil when no
      # user is found; callers raise RecordNotFound as appropriate.
      def resolve_scim_user(id: nil, username: nil)
        model = Scimaenaga.config.scim_users_model
        return model.scim_resolve(@company, id: id, username: username) if model.respond_to?(:scim_resolve)

        conditions =
          if id.present?
            { id: id }
          else
            { Scimaenaga.config.queryable_user_attributes[:userName] => username }
          end

        user = @company.public_send(Scimaenaga.config.scim_users_scope).find_by(conditions)
        if user.nil? && @company.respond_to?(:users_from_groups)
          user = @company.users_from_groups.find_by(conditions)
        end
        user
      end

      def permitted_user_params
        Scimaenaga.config.mutable_user_attributes.each.with_object({}) do |attribute, hash|
          hash[attribute] = find_value_for(attribute)
        end
      end

      def controller_schema
        Scimaenaga.config.mutable_user_attributes_schema
      end

      def patch_associations(user, operations)
        association_params = {}

        operations.each do |operation|
          next unless operation.association.present?
          association_params[operation.association] = {} unless association_params.has_key?(operation.association)

          association_params[operation.association][operation.path_sp] = operation.value
        end

        association_params.each do |association, params|
          params[:company_id] = @company.id
          helper_method = Scimaenaga.config.user_association_schemas[association][:helper_method]

          user.public_send(helper_method, params)
        end
      end

      def update_or_create_associations(user)
        Scimaenaga.config.user_association_schemas.each do |_key, schema|
          params = { company_id: @company.id }

          schema.keys.excluding(:helper_method).each do |key|
            value = find_value_for(key)
            params[key] = value unless value.blank?
          end

          user.public_send(schema[:helper_method], params)
        end
      end
  end
end
