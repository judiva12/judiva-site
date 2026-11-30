-- Judiva güncelleme 6: personel yalnızca kendi müşterilerini görsün (müdür hepsini)
-- Supabase > SQL Editor > New query: bu dosyanın tamamını yapıştırıp Run'a basın. Tekrar çalıştırmak güvenlidir.
--
-- Personel bir müşteriyi şu durumlarda görür:
--   * müşteri kaydı ona aitse (kendisi eklediyse / teklifini o hazırladıysa / müşteri sepette onu seçtiyse)
--   * ya da o müşteriye onun adına açılmış bir teklif varsa
-- Siteden üye olup henüz personel seçmemiş ("Daha önce görüşmedim") müşterileri yalnızca müdür görür.

-- Müşterinin sorumlu personeli
alter table public.customers add column if not exists staff_id uuid references public.team (id) on delete set null;
create index if not exists customers_staff_idx on public.customers (staff_id);
create index if not exists offers_customer_idx on public.offers ((data->>'customerId'));

-- Giriş yapan ekip üyesi bu müşteriyi görebilir mi
create or replace function public.staff_sees_customer(p_id text, p_staff uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select is_mgr()
      or (p_staff is not null and p_staff = my_team_id())
      or exists (select 1 from offers o where o.data->>'customerId' = p_id and o.staff_id = my_team_id());
$$;

-- Sorumlu personel sunucuda yazılır: ekip üyesi eklerse kendisi, müşteri eklerse sepette seçtiği personel.
-- Bir kez atanınca yalnızca müdür değiştirebilir.
create or replace function public.customers_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    if not (old.auth_id is null and new.auth_id = auth.uid() and current_setting('judiva.claim', true) = 'on')
       and not (new.auth_id is null and current_setting('judiva.reset', true) = 'on') then
      new.auth_id := old.auth_id;
    end if;
    if not (is_mgr() or coalesce(current_setting('judiva.assign', true), '') = 'on') then
      new.staff_id := coalesce(old.staff_id,
        case when is_team() then my_team_id() else (select t.id from team t where t.id::text = new.data->>'repId') end);
    end if;
  elsif is_team() then
    new.auth_id := null;
    new.staff_id := my_team_id();
  else
    new.auth_id := auth.uid();
    new.staff_id := (select t.id from team t where t.id::text = new.data->>'repId');
  end if;
  return new;
end $$;

drop policy if exists customers_read on public.customers;
create policy customers_read on public.customers for select
  using (auth_id = auth.uid() or (is_team() and staff_sees_customer(id, staff_id)));
drop policy if exists customers_update on public.customers;
create policy customers_update on public.customers for update
  using (auth_id = auth.uid() or (is_team() and staff_sees_customer(id, staff_id)))
  with check (is_team() or auth_id = auth.uid());

-- Şifre sıfırlamayı da yalnızca müşteriyi görebilen ekip üyesi yapabilsin
create or replace function public.customer_reset(p_id text) returns void
language plpgsql security definer set search_path = public as $$
declare v_auth uuid;
begin
  if not (is_team() and exists (select 1 from customers c where c.id = p_id and staff_sees_customer(c.id, c.staff_id))) then
    raise exception 'Bu müşteri için yetkiniz yok';
  end if;
  select auth_id into v_auth from customers where id = p_id;
  if v_auth is null then raise exception 'Bu müşterinin üyeliği yok'; end if;
  perform set_config('judiva.reset', 'on', true);
  update customers set auth_id = null where id = p_id;
  update offers set auth_id = null where auth_id = v_auth;
  perform set_config('judiva.reset', 'off', true);
  delete from auth.users where id = v_auth;
end $$;

grant execute on function public.staff_sees_customer(text, uuid) to authenticated;

-- Var olan müşterilere sorumlu personel ata:
-- ilk teklifini hazırlayan personel, yoksa sepette seçtiği personel, yoksa kaydı ekleyen kişi.
do $$ begin
  perform set_config('judiva.assign', 'on', true);
  update public.customers c set staff_id = coalesce(
    (select o.staff_id from public.offers o where o.data->>'customerId' = c.id and o.staff_id is not null order by o.created_at limit 1),
    (select t.id from public.team t where t.id::text = c.data->>'repId'),
    (select t.id from public.team t
      where c.data->>'source' ~ '^(Personel|Elle eklendi): '
        and t.name = regexp_replace(regexp_replace(c.data->>'source', '^(Personel|Elle eklendi): ', ''), ' \(Müdür\)$', '')
      limit 1))
  where c.staff_id is null;
  perform set_config('judiva.assign', 'off', true);
end $$;
