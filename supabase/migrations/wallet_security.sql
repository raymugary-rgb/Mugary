-- Carteira (só o servidor escreve)
create table public.wallet_entries(
  id bigint generated always as identity primary key, user_id uuid not null references public.profiles(id),
  amount int not null, kind text not null check (kind in ('venda','compra','reembolso','levantamento','devolucao')),
  order_id bigint references public.orders(id), withdrawal_id bigint, test boolean not null, created_at timestamptz not null default now());
create unique index wallet_once on public.wallet_entries(order_id, kind) where order_id is not null;
create table public.withdrawals(
  id bigint generated always as identity primary key, user_id uuid not null references public.profiles(id),
  amount int not null check (amount >= 1000), destination text not null check (char_length(destination) between 9 and 40),
  status text not null default 'pedido' check (status in ('pedido','pago','recusado')), test boolean not null, created_at timestamptz not null default now());
alter table public.wallet_entries enable row level security;
alter table public.withdrawals enable row level security;
revoke all on public.wallet_entries, public.withdrawals from anon, authenticated;
grant select on public.wallet_entries, public.withdrawals to authenticated;
create policy wallet_read on public.wallet_entries for select to authenticated using (user_id = (select auth.uid()) or private.is_admin());
create policy withdrawals_read on public.withdrawals for select to authenticated using (user_id = (select auth.uid()) or private.is_admin());

create function private.wallet_balance(p_user uuid, p_test boolean) returns int language sql stable security definer set search_path to '' as
$$ select coalesce(sum(amount),0)::int from public.wallet_entries where user_id = p_user and test = p_test $$;

create function private.wallet_orders() returns trigger language plpgsql security definer set search_path to '' as $$
declare v_test boolean; c public.wallet_entries;
begin
  if new.status = old.status then return new; end if;
  select * into c from public.wallet_entries where order_id = new.id and kind = 'compra';
  if new.status = 'Concluída' then
    v_test := case when c.id is not null then c.test
      else not exists (select 1 from public.payments where order_id = new.id and status = 'PAGO') end;
    insert into public.wallet_entries(user_id,amount,kind,order_id,test) values (new.seller,new.price,'venda',new.id,v_test) on conflict do nothing;
  elsif new.status in ('Cancelada','Reembolsada') and c.id is not null then
    insert into public.wallet_entries(user_id,amount,kind,order_id,test) values (new.buyer,-c.amount,'reembolso',new.id,c.test) on conflict do nothing;
  end if;
  return new;
end $$;
create trigger orders_wallet after update of status on public.orders for each row execute function private.wallet_orders();

-- Compra entregue há mais de 48 h sem reclamação é concluída e o vendedor recebe.
create function private.auto_confirm() returns void language plpgsql security definer set search_path to '' as $$
declare r record;
begin
  for r in select o.id from public.orders o where o.status = 'Entregue'
      and (select max(e.at) from public.order_events e where e.order_id = o.id) < now() - interval '48 hours' for update skip locked loop
    update public.orders set status = 'Concluída' where id = r.id;
    insert into public.order_events(order_id,status) values (r.id,'Concluída');
  end loop;
end $$;

create function private.my_wallet() returns json language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); v_test boolean := not (select paypay_on from private.pay_config);
begin
  if me is null then return null; end if;
  perform private.auto_confirm();
  return json_build_object('test', v_test, 'balance', private.wallet_balance(me, v_test),
    'pending', (select coalesce(sum(price),0) from public.orders where seller = me and status not in ('Concluída','Cancelada','Reembolsada','Aguarda pagamento')),
    'moves', (select coalesce(json_agg(x),'[]') from (select w.amount, w.kind, w.created_at, o.track from public.wallet_entries w
        left join public.orders o on o.id = w.order_id where w.user_id = me and w.test = v_test order by w.id desc limit 50) x),
    'withdrawals', (select coalesce(json_agg(x),'[]') from (select amount, status, destination, created_at from public.withdrawals
        where user_id = me and test = v_test order by id desc limit 20) x));
end $$;

create function private.request_withdrawal(p_amount int, p_destination text) returns void language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); v_test boolean := not (select paypay_on from private.pay_config); v_id bigint; v_dest text;
begin
  if me is null or not private.is_verified() then raise exception 'Só vendedores verificados podem levantar'; end if;
  v_dest := regexp_replace(upper(coalesce(p_destination,'')), '[^A-Z0-9]', '', 'g');
  if v_dest !~ '^(9[0-9]{8}|AO06[0-9]{21})$' then raise exception 'Indique um número de 9 dígitos ou um IBAN AO06 válido'; end if;
  if p_amount is null or p_amount < 1000 then raise exception 'O mínimo é 1 000 Kz'; end if;
  perform pg_advisory_xact_lock(hashtext(me::text));
  if private.wallet_balance(me, v_test) < p_amount then raise exception 'Saldo insuficiente'; end if;
  insert into public.withdrawals(user_id,amount,destination,test) values (me,p_amount,v_dest,v_test) returning id into v_id;
  insert into public.wallet_entries(user_id,amount,kind,withdrawal_id,test) values (me,-p_amount,'levantamento',v_id,v_test);
end $$;

create function private.decide_withdrawal(p_id bigint, p_paid boolean) returns void language plpgsql security definer set search_path to '' as $$
declare w public.withdrawals;
begin
  if not private.is_admin() then raise exception 'Não permitido'; end if;
  select * into w from public.withdrawals where id = p_id for update;
  if not found or w.status <> 'pedido' then raise exception 'Pedido já tratado'; end if;
  update public.withdrawals set status = case when p_paid then 'pago' else 'recusado' end where id = w.id;
  if not p_paid then insert into public.wallet_entries(user_id,amount,kind,withdrawal_id,test) values (w.user_id,w.amount,'devolucao',w.id,w.test); end if;
  insert into public.notifications(user_id,body,kind) values (w.user_id,
    case when p_paid then 'Levantamento pago: ' || w.amount || ' Kz' else 'Levantamento recusado. O valor voltou à carteira.' end, 'wallet');
end $$;

-- Ligações nas notificações
alter table public.notifications add column kind text not null default '', add column ref bigint;

create or replace function private.notify_message() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  insert into public.notifications(user_id, body, kind, ref)
  select case when new.sender = c.buyer then c.seller else c.buyer end,
    case when new.offer is null then 'Nova mensagem sobre ' else 'Nova proposta sobre ' end || l.title, 'chat', c.id
  from public.conversations c join public.listings l on l.id = c.listing_id where c.id = new.conversation_id;
  return new;
end $$;

create or replace function private.notify_order() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  insert into public.notifications(user_id, body, kind, ref)
  select u, o.track || ' (' || o.title || '): ' || case
    when new.status = 'Paga' then case when u = o.seller then 'vendido e pago! Prepare e envie a encomenda' else 'compra registada' end
    when new.status = 'Aguarda pagamento' then case when u = o.seller then 'há um comprador a pagar, ainda não entregue' else 'conclua o pagamento' end
    when new.status = 'Concluída' and u = o.seller then 'concluída. O dinheiro está na sua carteira'
    when new.status = 'Em verificação electrónica' and l.category not in ('Telemóveis','Electrónica') then 'Em verificação de autenticidade'
    else new.status end, 'order', o.id
  from public.orders o join public.listings l on l.id = o.listing_id, unnest(array[o.buyer, o.seller]) u where o.id = new.order_id;
  return new;
end $$;

create or replace function private.notify_verification() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.status <> old.status and new.status in ('approved','rejected') then
    insert into public.notifications(user_id, body, kind) values (new.user_id,
      case when new.status = 'approved' then 'Identidade aprovada. Já pode vender.' else 'Verificação recusada. Envie novamente uma foto nítida do BI.' end, 'sell');
  end if;
  return new;
end $$;

-- Pagar com o saldo
create or replace function private.create_order(p_listing bigint, p_delivery text, p_point text, p_address text, p_verify boolean, p_pay text)
returns bigint language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); l public.listings; v_price int; v_total int; v_id bigint; v_status text := 'Paga';
  v_on boolean := (select paypay_on from private.pay_config);
begin
  if me is null then raise exception 'Entre na sua conta'; end if;
  perform pg_advisory_xact_lock(hashtext(me::text));
  if v_on and p_pay <> 'Saldo Mugary' then
    if p_pay not in ('PayPay','Multicaixa Express','Referência Multicaixa') then raise exception 'Forma de pagamento inválida'; end if;
    if (select count(*) from public.orders where buyer = me and status = 'Aguarda pagamento') >= 3 then
      raise exception 'Tem pagamentos por concluir. Pague ou cancele primeiro'; end if;
    v_status := 'Aguarda pagamento';
  end if;
  select * into l from public.listings where id = p_listing for update;
  if not found or l.status <> 'active' or l.blocked then raise exception 'Este artigo já não está disponível'; end if;
  if l.seller = me then raise exception 'Não pode comprar o seu próprio artigo'; end if;
  if p_delivery = 'Ponto de recolha' and p_point not in ('Ponto Talatona (exemplo)','Ponto Kilamba (exemplo)','Ponto Maianga (exemplo)') then raise exception 'Ponto inválido'; end if;
  if p_delivery = 'Entrega ao domicílio' and coalesce(trim(p_address),'') = '' then raise exception 'Indique a morada'; end if;
  select least(l.price, m.offer) into v_price from public.messages m join public.conversations c on c.id = m.conversation_id
    where c.listing_id = l.id and c.buyer = me and m.offer_status = 'accepted' order by m.id desc limit 1;
  v_price := coalesce(v_price, l.price);
  v_total := v_price + round(v_price * 0.05 + 200)
    + case p_delivery when 'Ponto de recolha' then 1500 when 'Entrega ao domicílio' then 3000 else 0 end
    + case when p_verify then 5000 else 0 end;
  if p_pay = 'Saldo Mugary' and private.wallet_balance(me, not v_on) < v_total then raise exception 'Saldo insuficiente na carteira'; end if;
  update public.listings set status = 'sold' where id = l.id;
  insert into public.orders(listing_id,buyer,seller,title,price,total,delivery,point,verify,pay,status)
    values (l.id, me, l.seller, l.title, v_price, v_total, p_delivery,
      case when p_delivery = 'Ponto de recolha' then p_point else '' end, coalesce(p_verify,false), left(p_pay,40), v_status)
    returning id into v_id;
  if p_pay = 'Saldo Mugary' then
    insert into public.wallet_entries(user_id,amount,kind,order_id,test) values (me,-v_total,'compra',v_id,not v_on); end if;
  insert into public.order_codes values (v_id, lpad(floor(random()*1000000)::int::text, 6, '0'));
  insert into public.order_addresses values (v_id, left(coalesce(p_address,''),200));
  insert into public.order_events(order_id,status) values (v_id, v_status);
  return v_id;
end $$;

-- Segurança 1: código de levantamento só admite 5 tentativas erradas por hora
create table private.code_attempts(order_id bigint not null, at timestamptz not null default now());
alter function private.order_action(bigint,text,text) rename to order_action_base;
create function private.order_action(p_order bigint, p_action text, p_value text) returns text language plpgsql security definer set search_path to '' as $$
declare r text;
begin
  if p_action = 'advance' and (select count(*) from private.code_attempts where order_id = p_order and at > now() - interval '1 hour') >= 5 then
    raise exception 'Demasiadas tentativas de código. Aguarde uma hora'; end if;
  r := private.order_action_base(p_order, p_action, p_value);
  if r = 'código errado' then insert into private.code_attempts(order_id) values (p_order); end if;
  return r;
end $$;
revoke all on function private.order_action_base(bigint,text,text) from public, anon, authenticated;

-- Segurança 2: artigo com compra em curso não volta à venda pelas mãos do vendedor
create or replace function private.guard_blocked() returns trigger language plpgsql set search_path to '' as $$
begin
  if current_user = 'authenticated' and not private.is_admin() and (new.blocked is distinct from old.blocked
      or new.seller is distinct from old.seller or new.id is distinct from old.id or new.created_at is distinct from old.created_at
      or (old.status = 'sold' and new.status = 'active')
      or (old.status <> 'active' and new.status = 'active' and private.has_order(old.id))) then
    raise exception 'Não permitido';
  end if;
  return new;
end $$;
create function private.has_order(p_listing bigint) returns boolean language sql stable security definer set search_path to '' as
$$ select exists (select 1 from public.orders where listing_id = p_listing and status not in ('Cancelada','Reembolsada')) $$;

-- Segurança 3: limite contra envio em massa
create function private.throttle() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if tg_table_name = 'messages' then
    if (select count(*) from public.messages where sender = new.sender and created_at > now() - interval '1 minute') >= 20 then
      raise exception 'Demasiadas mensagens. Aguarde um minuto'; end if;
  elsif (select count(*) from public.reports where reporter = new.reporter and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'Demasiadas denúncias. Aguarde';
  end if;
  return new;
end $$;
create trigger messages_throttle before insert on public.messages for each row execute function private.throttle();
create trigger reports_throttle before insert on public.reports for each row execute function private.throttle();

-- Segurança 4: retirar permissões de escrita desnecessárias
revoke insert, update, delete, truncate, references, trigger on all tables in schema public from anon;
revoke truncate, references, trigger on all tables in schema public from authenticated;

-- Rastreio por código: devolve só o estado, sem nomes, preços ou moradas
create function private.track_order(p_track text) returns json language sql stable security definer set search_path to '' as $$
  select json_build_object('track', o.track, 'status', o.status, 'delivery', o.delivery, 'point', o.point,
    'tech', coalesce((select l.category in ('Telemóveis','Electrónica') from public.listings l where l.id = o.listing_id), true),
    'events', (select json_agg(json_build_array(e.status, e.at) order by e.id) from public.order_events e where e.order_id = o.id))
  from public.orders o where o.track = upper(trim(p_track)) $$;

-- Invólucros expostos à API
create function public.my_wallet() returns json language sql set search_path to '' as $$ select private.my_wallet() $$;
create function public.request_withdrawal(p_amount int, p_destination text) returns void language sql set search_path to '' as $$ select private.request_withdrawal(p_amount,p_destination) $$;
create function public.decide_withdrawal(p_id bigint, p_paid boolean) returns void language sql set search_path to '' as $$ select private.decide_withdrawal(p_id,p_paid) $$;
create function public.track_order(p_track text) returns json language sql stable set search_path to '' as $$ select private.track_order(p_track) $$;

revoke all on function private.wallet_balance(uuid,boolean), private.wallet_orders(), private.auto_confirm(), private.throttle() from public, anon, authenticated;
revoke all on function private.my_wallet(), private.request_withdrawal(int,text), private.decide_withdrawal(bigint,boolean), private.order_action(bigint,text,text), private.has_order(bigint), private.track_order(text) from public;
revoke all on function public.my_wallet(), public.request_withdrawal(int,text), public.decide_withdrawal(bigint,boolean), public.track_order(text) from public;
grant execute on function private.my_wallet(), private.request_withdrawal(int,text), private.decide_withdrawal(bigint,boolean), private.order_action(bigint,text,text), private.has_order(bigint) to authenticated;
grant execute on function public.my_wallet(), public.request_withdrawal(int,text), public.decide_withdrawal(bigint,boolean) to authenticated;
grant execute on function private.track_order(text), public.track_order(text) to anon, authenticated;
grant usage on schema private to anon;
