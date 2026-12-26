# frozen_string_literal: true

class CreateExcomConsentTables < ActiveRecord::Migration[7.2]
  def change
    create_table :excom_consent_motions do |t|
      t.bigint :post_id, null: false
      t.jsonb :state, null: false, default: {}
      t.bigint :next_run_at
      t.timestamps
    end
    add_index :excom_consent_motions, :post_id, unique: true
    add_index :excom_consent_motions, :next_run_at

    create_table :excom_consent_receipts do |t|
      t.references :motion, null: false, foreign_key: { to_table: :excom_consent_motions }
      t.uuid :request_id, null: false
      t.bigint :user_id, null: false
      t.string :choice, null: false
      t.bigint :received_at, null: false
      t.bigint :applied_at
      t.string :result
    end
    add_index :excom_consent_receipts, %i[motion_id request_id], unique: true
    add_index :excom_consent_receipts, %i[motion_id id], where: "applied_at IS NULL"

    create_table :excom_consent_notices do |t|
      t.references :motion, null: false, foreign_key: { to_table: :excom_consent_motions }
      t.string :delivery_key, null: false
      t.string :audience, null: false
      t.text :body, null: false
      t.datetime :created_at, null: false
    end
    add_index :excom_consent_notices, %i[motion_id delivery_key], unique: true
  end
end
