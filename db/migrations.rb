# frozen_string_literal: true

require "spinoff"

module SpinLetter
  MIGRATIONS = [
    Spinoff::Migration.new(1) do |schema|
      schema.create_table(:subscribers) do |t|
        t.primary_key :id
        t.string :email, null: false
        t.string :locale, null: false, default: "en"
        t.string :status, null: false, default: "pending"
        t.string :confirm_token, null: false
        t.string :unsub_token, null: false
        t.string :confirmed_at
        t.string :unsubscribed_at
        t.string :created_at, null: false
        t.string :updated_at, null: false
      end
      schema.add_index(:subscribers, :email, unique: true)
      schema.add_index(:subscribers, :confirm_token, unique: true)
      schema.add_index(:subscribers, :unsub_token, unique: true)
      schema.add_index(:subscribers, [:locale, :status])

      schema.create_table(:posts) do |t|
        t.primary_key :id
        t.string :locale, null: false
        t.string :guid, null: false
        t.string :title, null: false
        t.string :url, null: false
        t.text :summary, null: false, default: ""
        t.string :published_at, null: false
        t.string :sent_at
        t.string :created_at, null: false
      end
      schema.add_index(:posts, [:locale, :guid], unique: true)

      schema.create_table(:outbox) do |t|
        t.primary_key :id
        t.string :to_email, null: false
        t.string :subject, null: false
        t.text :text_body, null: false
        t.text :html_body, null: false
        t.string :list_unsubscribe, null: false, default: ""
        t.string :status, null: false, default: "pending"
        t.integer :attempts, null: false, default: 0
        t.integer :next_attempt_at, null: false, default: 0
        t.text :last_error
        t.string :sent_at
        t.string :created_at, null: false
      end
      schema.add_index(:outbox, [:status, :next_attempt_at])
    end,
    Spinoff::Migration.new(2) do |schema|
      schema.add_column(:outbox, :priority, :integer, null: false, default: 0)
      schema.add_index(:outbox, [:status, :sent_at])
    end
  ].freeze
end
