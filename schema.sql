begin;

alter table public.roastery_products
  add column if not exists extra_price_per_kg numeric(10,2) not null default 0;

alter table public.roastery_options
  add column if not exists fixed_price numeric(10,2) not null default 0;

alter table public.roastery_orders
  add column if not exists delivery_fee numeric(10,2) not null default 0;

alter table public.roastery_order_items
  add column if not exists quantity integer not null default 1;

update public.roastery_options
set name_ar = 'رسوم التوصيل',
    name_en = 'Delivery fee',
    extra_price_per_kg = 0,
    fixed_price = 0,
    active = true,
    sort_order = 1
where option_group = 'delivery';

insert into public.roastery_options
  (option_group, name_ar, name_en, extra_price_per_kg, weight_grams, active, sort_order, fixed_price)
select 'delivery', 'رسوم التوصيل', 'Delivery fee', 0, null, true, 1, 0
where not exists (
  select 1
  from public.roastery_options
  where option_group = 'delivery'
);

create or replace function public.submit_roastery_order(
  p_customer_name text,
  p_customer_phone text,
  p_fulfillment text default 'pickup',
  p_address text default null,
  p_notes text default null,
  p_items jsonb default '[]'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
declare
  v_order_id uuid;
  v_order_num integer;
  v_item jsonb;
  v_product_id uuid;
  v_weight_option_id uuid;
  v_roast_option_id uuid;
  v_grind_option_id uuid;
  v_addon_option_id uuid;
  v_product_name text;
  v_roast_name text;
  v_grind_name text;
  v_addon_name text;
  v_weight_grams integer;
  v_quantity integer;
  v_product_price numeric(10,2);
  v_product_extra numeric(10,2);
  v_addon_extra numeric(10,2);
  v_unit_price_per_kg numeric(10,2);
  v_line_total numeric(12,2);
  v_subtotal numeric(12,2) := 0;
  v_delivery_fee numeric(10,2) := 0;
  v_total numeric(12,2);
  v_fulfillment text;
  v_item_count integer := 0;
begin
  if nullif(trim(p_customer_name), '') is null then
    raise exception 'اسم العميل مطلوب' using errcode = '22023';
  end if;
  if nullif(trim(p_customer_phone), '') is null then
    raise exception 'رقم الهاتف مطلوب' using errcode = '22023';
  end if;

  v_fulfillment := coalesce(nullif(lower(trim(p_fulfillment)), ''), 'pickup');
  if v_fulfillment not in ('pickup', 'delivery') then
    raise exception 'طريقة الاستلام غير صالحة' using errcode = '22023';
  end if;
  if v_fulfillment = 'delivery' and nullif(trim(p_address), '') is null then
    raise exception 'عنوان التوصيل مطلوب' using errcode = '22023';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' then
    raise exception 'قائمة الأصناف غير صالحة' using errcode = '22023';
  end if;
  if jsonb_array_length(p_items) = 0 then
    raise exception 'أضف صنفاً واحداً على الأقل' using errcode = '22023';
  end if;

  if v_fulfillment = 'delivery' then
    select fixed_price
      into v_delivery_fee
    from public.roastery_options
    where option_group = 'delivery' and active = true
    order by sort_order
    limit 1;
    if not found then
      raise exception 'رسوم التوصيل غير مهيأة في قاعدة البيانات' using errcode = '22023';
    end if;
  end if;

  insert into public.roastery_orders
    (customer_name, customer_phone, delivery_type, delivery_address, notes, total_amount, delivery_fee)
  values
    (trim(p_customer_name), trim(p_customer_phone), v_fulfillment,
     nullif(trim(p_address), ''), nullif(trim(p_notes), ''), 0, v_delivery_fee)
  returning id, order_number into v_order_id, v_order_num;

  for v_item in
    select value from jsonb_array_elements(p_items) as items(value)
  loop
    if jsonb_typeof(v_item) <> 'object' then
      raise exception 'تفاصيل أحد الأصناف غير صالحة' using errcode = '22023';
    end if;

    v_product_id := nullif(v_item->>'product_id', '')::uuid;
    v_weight_option_id := nullif(v_item->>'weight_option_id', '')::uuid;
    v_roast_option_id := nullif(v_item->>'roast_option_id', '')::uuid;
    v_grind_option_id := nullif(v_item->>'grind_option_id', '')::uuid;
    v_addon_option_id := nullif(v_item->>'addon_option_id', '')::uuid;
    v_quantity := nullif(v_item->>'quantity', '')::integer;

    if v_product_id is null or v_weight_option_id is null or
       v_roast_option_id is null or v_grind_option_id is null then
      raise exception 'معرّفات الصنف أو الاختيارات المطلوبة غير مكتملة' using errcode = '22023';
    end if;
    if v_quantity is null or v_quantity < 1 or v_quantity > 100 then
      raise exception 'كمية الصنف غير صالحة' using errcode = '22023';
    end if;

    select name_ar, price_per_kg, extra_price_per_kg
      into v_product_name, v_product_price, v_product_extra
    from public.roastery_products
    where id = v_product_id and active = true;
    if not found then
      raise exception 'صنف البن غير متاح حالياً' using errcode = '22023';
    end if;

    select weight_grams
      into v_weight_grams
    from public.roastery_options
    where id = v_weight_option_id and option_group = 'weight' and active = true;
    if not found or v_weight_grams is null or v_weight_grams < 1 then
      raise exception 'الوزن المختار غير متاح' using errcode = '22023';
    end if;

    select name_ar into v_roast_name
    from public.roastery_options
    where id = v_roast_option_id and option_group = 'roast' and active = true;
    if not found then
      raise exception 'درجة التحميص المختارة غير متاحة' using errcode = '22023';
    end if;

    select name_ar into v_grind_name
    from public.roastery_options
    where id = v_grind_option_id and option_group = 'grind' and active = true;
    if not found then
      raise exception 'درجة الطحن المختارة غير متاحة' using errcode = '22023';
    end if;

    v_addon_extra := 0;
    if v_addon_option_id is null then
      v_addon_name := 'سادة';
    else
      select name_ar, extra_price_per_kg
        into v_addon_name, v_addon_extra
      from public.roastery_options
      where id = v_addon_option_id and option_group = 'addon' and active = true;
      if not found then
        raise exception 'التحويجة المختارة غير متاحة' using errcode = '22023';
      end if;
    end if;

    v_unit_price_per_kg := v_product_price + v_product_extra + v_addon_extra;
    v_line_total := round((v_unit_price_per_kg * v_weight_grams * v_quantity) / 1000.0, 2);
    v_subtotal := v_subtotal + v_line_total;
    v_item_count := v_item_count + 1;

    insert into public.roastery_order_items
      (order_id, product_id, product_name, weight_grams, roast_level, grind_level,
       addon_name, unit_price_per_kg, line_total, quantity)
    values
      (v_order_id, v_product_id, v_product_name, v_weight_grams, v_roast_name, v_grind_name,
       v_addon_name, v_unit_price_per_kg, v_line_total, v_quantity);
  end loop;

  v_total := v_subtotal + v_delivery_fee;
  update public.roastery_orders
  set total_amount = v_total
  where id = v_order_id;

  return jsonb_build_object(
    'ok', true,
    'order_id', v_order_id,
    'order_number', v_order_num,
    'subtotal', v_subtotal,
    'delivery_fee', v_delivery_fee,
    'total_amount', v_total,
    'total', v_total,
    'item_count', v_item_count
  );
end;
$function$;

create or replace function public.submit_roastery_order(p_order jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
begin
  if p_order is null or jsonb_typeof(p_order) <> 'object' then
    raise exception 'بيانات الطلب غير صالحة' using errcode = '22023';
  end if;

  return public.submit_roastery_order(
    coalesce(p_order->>'customer_name', p_order->>'customerName'),
    coalesce(p_order->>'customer_phone', p_order->>'phone'),
    coalesce(p_order->>'fulfillment', p_order->>'delivery_type'),
    coalesce(p_order->>'address', p_order->>'delivery_address'),
    p_order->>'notes',
    coalesce(p_order->'items', '[]'::jsonb)
  );
end;
$function$;

create or replace function public.roastery_api(
  p_pin text,
  p_action text,
  p_payload jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
declare
  v_role text;
  v_result jsonb;
begin
  select role into v_role
  from public.roastery_pins
  where pin_hash = crypt(p_pin, pin_hash)
  limit 1;

  if v_role is null then
    return jsonb_build_object('ok', false, 'error', 'INVALID_PIN');
  end if;

  if p_action = 'verify_pin' then
    return jsonb_build_object('ok', true, 'role', v_role);
  elsif p_action = 'list_orders' then
    select coalesce(jsonb_agg(o_data order by created_at desc), '[]'::jsonb)
      into v_result
    from (
      select jsonb_build_object(
        'id', o.id,
        'order_number', o.order_number,
        'customer_name', o.customer_name,
        'customer_phone', o.customer_phone,
        'delivery_type', o.delivery_type,
        'fulfillment', o.delivery_type,
        'delivery_address', o.delivery_address,
        'address', coalesce(o.delivery_address, case when o.delivery_type = 'pickup' then 'استلام من المطحنة' else '-' end),
        'notes', o.notes,
        'total_amount', o.total_amount,
        'total', o.total_amount,
        'subtotal', o.total_amount - o.delivery_fee,
        'delivery_fee', o.delivery_fee,
        'status', o.status,
        'created_at', o.created_at,
        'items', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', i.id,
            'product_name', i.product_name,
            'weight_grams', i.weight_grams,
            'roast_level', i.roast_level,
            'roast', i.roast_level,
            'grind_level', i.grind_level,
            'grind', i.grind_level,
            'addon_name', i.addon_name,
            'addon', i.addon_name,
            'quantity', i.quantity,
            'unit_price_per_kg', i.unit_price_per_kg,
            'line_total', i.line_total,
            'total', i.line_total
          ))
          from public.roastery_order_items i
          where i.order_id = o.id
        ), '[]'::jsonb)
      ) as o_data,
      o.created_at
      from public.roastery_orders o
      order by o.created_at desc
      limit 100
    ) sub;
    return jsonb_build_object('ok', true, 'role', v_role, 'orders', v_result);
  elsif p_action = 'update_order_status' then
    update public.roastery_orders
    set status = p_payload->>'status'
    where id = coalesce(nullif(p_payload->>'order_id', ''), nullif(p_payload->>'id', ''))::uuid;
    return jsonb_build_object('ok', true);
  elsif p_action = 'admin_list_catalog' and v_role = 'admin' then
    select jsonb_build_object(
      'ok', true,
      'products', coalesce((
        select jsonb_agg(p order by sort_order, created_at)
        from public.roastery_products p
      ), '[]'::jsonb),
      'options', coalesce((
        select jsonb_agg(op order by option_group, sort_order)
        from public.roastery_options op
      ), '[]'::jsonb)
    ) into v_result;
    return v_result;
  elsif p_action = 'upsert_product' and v_role = 'admin' then
    if nullif(p_payload->>'id', '') is not null then
      update public.roastery_products
      set name_ar = p_payload->>'name_ar',
          name_en = p_payload->>'name_en',
          category = coalesce(p_payload->>'category', 'blends'),
          price_per_kg = (p_payload->>'price_per_kg')::numeric,
          extra_price_per_kg = coalesce(nullif(p_payload->>'extra_price_per_kg', '')::numeric, 0),
          description_ar = p_payload->>'description_ar',
          image_url = p_payload->>'image_url',
          active = coalesce((p_payload->>'active')::boolean, true),
          sort_order = coalesce((p_payload->>'sort_order')::integer, 0)
      where id = (p_payload->>'id')::uuid;
    else
      insert into public.roastery_products
        (name_ar, name_en, category, price_per_kg, extra_price_per_kg,
         description_ar, image_url, active, sort_order)
      values
        (p_payload->>'name_ar', p_payload->>'name_en',
         coalesce(p_payload->>'category', 'blends'),
         (p_payload->>'price_per_kg')::numeric,
         coalesce(nullif(p_payload->>'extra_price_per_kg', '')::numeric, 0),
         p_payload->>'description_ar', p_payload->>'image_url',
         coalesce((p_payload->>'active')::boolean, true),
         coalesce((p_payload->>'sort_order')::integer, 0));
    end if;
    return jsonb_build_object('ok', true);
  elsif p_action = 'delete_product' and v_role = 'admin' then
    delete from public.roastery_products
    where id = (p_payload->>'id')::uuid;
    return jsonb_build_object('ok', true);
  end if;

  return jsonb_build_object('ok', false, 'error', 'UNAUTHORIZED_OR_UNKNOWN_ACTION');
end;
$function$;

commit;
