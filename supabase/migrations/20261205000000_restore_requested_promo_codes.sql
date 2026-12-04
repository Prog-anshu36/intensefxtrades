-- Restore the requested public offers without clearing earlier claims.
insert into public.vip_access_codes
  (key_hash, product_code, duration_hours, max_redemptions_per_account,
   price_inr, active, no_expiry, code_label, note)
values
  (encode(sha256(convert_to('NEWFX', 'UTF8')), 'hex'),
   'red', 6, 2, 0, true, false, 'NEWFX', 'Public free trial'),
  (encode(sha256(convert_to('FIRST9', 'UTF8')), 'hex'),
   'purple', 24, 1, 9, false, false, 'FIRST9',
   'Inactive until verified payment fulfillment supports this offer')
on conflict (key_hash) do update set
  product_code = excluded.product_code,
  duration_hours = excluded.duration_hours,
  max_redemptions_per_account = excluded.max_redemptions_per_account,
  price_inr = excluded.price_inr,
  active = excluded.active,
  no_expiry = excluded.no_expiry,
  code_label = excluded.code_label,
  note = excluded.note;
