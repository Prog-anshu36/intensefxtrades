-- Make every currently active shared VIP key reusable and non-expiring.
-- Preserve the plan already assigned to each key. Existing claim rows remain
-- as history, while a surrogate primary key allows repeated claims by the
-- same account and key.

alter table public.vip_access_codes
  add column if not exists duration_hours integer check (duration_hours is null or duration_hours > 0),
  add column if not exists max_redemptions_per_account integer check (max_redemptions_per_account is null or max_redemptions_per_account > 0),
  add column if not exists price_inr integer not null default 0 check (price_inr >= 0),
  add column if not exists no_expiry boolean not null default false;

alter table public.vip_access_claims drop constraint if exists vip_access_claims_pkey;
alter table public.vip_access_claims add column if not exists id bigint generated always as identity;
alter table public.vip_access_claims add primary key (id);
create index if not exists vip_access_claims_user_key_idx
  on public.vip_access_claims (user_id, key_hash);

-- These are the four built-in VIP keys from the original shared-key migration.
-- Promo codes remain governed by their own duration and per-account limits.
update public.vip_access_codes
set duration_hours = null,
    max_redemptions_per_account = null,
    price_inr = 0,
    no_expiry = true
where active and key_hash in (
  'e24dd2210803b4737a9bd9e3163a4ca807b63201c3bc32b68fb122ca52efff36',
  '5a6760b9655e8eeecffb6262fffce2a8fec81ef0d30a65bffa148b789727885b',
  '1a80b0691b696fe18dbc9e94722bc7bb2325d76078bda9fdd0c1760bd4cd9864',
  '07ed400759a0f606a8b5bfa84712aabe7d1b1c45cb6536c8a5727446b6647b84'
);

comment on column public.vip_access_codes.max_redemptions_per_account is
  'NULL means the shared key can be redeemed repeatedly by the same account.';
comment on column public.vip_access_codes.no_expiry is
  'When true, redemption grants access without an end date.';

create or replace function public.redeem_vip_key(redemption_key text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  hash text;
  product text;
  plan text;
  ends timestamptz;
  attempts_count integer;
  sub public.subscriptions%rowtype;
  private_key public.vip_redemptions%rowtype;
  shared boolean := false;
  duration_h integer;
  max_redemptions integer;
  redemption_count integer;
  no_exp boolean;
begin
  if uid is null then
    raise exception 'Authentication required';
  end if;

  if length(trim(redemption_key)) < 3 or length(redemption_key) > 256 then
    return jsonb_build_object('ok', false, 'reason', 'invalid');
  end if;

  insert into public.vip_access_attempts values (uid, now(), 1)
  on conflict (user_id) do update set
    attempts = case
      when public.vip_access_attempts.window_started > now() - interval '1 minute'
        then public.vip_access_attempts.attempts + 1
      else 1
    end,
    window_started = case
      when public.vip_access_attempts.window_started > now() - interval '1 minute'
        then public.vip_access_attempts.window_started
      else now()
    end
  returning attempts into attempts_count;

  if attempts_count > 5 then
    return jsonb_build_object('ok', false, 'reason', 'rate_limited');
  end if;

  select * into sub
  from public.subscriptions
  where user_id = uid
  for update;

  if not found then
    raise exception 'Subscription record is missing';
  end if;

  hash := encode(sha256(convert_to(trim(redemption_key), 'UTF8')), 'hex');

  select product_code, duration_hours, max_redemptions_per_account, no_expiry
  into product, duration_h, max_redemptions, no_exp
  from public.vip_access_codes
  where key_hash = hash and active;

  if found then
    shared := true;

    select count(*) into redemption_count
    from public.vip_access_claims
    where user_id = uid and key_hash = hash;

    if max_redemptions is not null and redemption_count >= max_redemptions then
      return jsonb_build_object('ok', false, 'reason', 'exhausted');
    end if;

    ends := case
      when coalesce(no_exp, false) then null
      else now() + make_interval(hours => coalesce(duration_h, 720))
    end;
    plan := case when product = 'golden_vip' then 'red' else product end;
  else
    select * into private_key
    from public.vip_redemptions
    where key_hash = hash
    for update;

    if not found then
      return jsonb_build_object('ok', false, 'reason', 'invalid');
    end if;
    if private_key.redeemed_at is not null then
      return jsonb_build_object('ok', false, 'reason', 'used');
    end if;
    if private_key.expires_at <= now() or private_key.subscription_ends_at <= now() then
      return jsonb_build_object('ok', false, 'reason', 'expired');
    end if;

    plan := private_key.plan_code;
    product := plan;
    ends := private_key.subscription_ends_at;
  end if;

  if sub.status in ('active', 'trialing')
     and (sub.current_period_end is null or sub.current_period_end > now())
     and array_position(
       array['blue', 'green', 'purple', 'red', 'golden_vip'],
       case when sub.product_code = 'golden_vip' then sub.product_code else sub.plan_code end
     ) > array_position(array['blue', 'green', 'purple', 'red', 'golden_vip'], product)
  then
    return jsonb_build_object('ok', false, 'reason', 'downgrade');
  end if;

  if shared then
    insert into public.vip_access_claims (user_id, key_hash) values (uid, hash);
  else
    update public.vip_redemptions
    set redeemed_by = uid, redeemed_at = now()
    where key_hash = hash;
  end if;

  update public.subscriptions
  set plan_code = plan,
      product_code = product,
      status = 'active',
      provider = 'vip',
      current_period_end = ends,
      provider_subscription_id = null,
      billing_interval = case
        when not shared then null
        when coalesce(no_exp, false) then 'unlimited'
        else coalesce(duration_h, 720) || ' hours'
      end,
      cancel_at_period_end = false,
      cancelled_at = null,
      grace_period_end = null,
      updated_at = now()
  where user_id = uid;

  insert into public.subscription_history
    (user_id, plan_code, status, event_type, provider, details)
  values
    (uid, plan, 'active', 'vip_redeemed', 'vip',
     jsonb_build_object('product', product, 'ends_at', ends, 'no_expiry', coalesce(no_exp, false)));

  return jsonb_build_object('ok', true, 'ends_at', ends, 'unlimited', coalesce(no_exp, false));
end;
$$;

revoke all on function public.redeem_vip_key(text) from public, anon;
grant execute on function public.redeem_vip_key(text) to authenticated;
