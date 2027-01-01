{{#
  traffic_order - заказ пакета трафика одной транзакцией. Вызывает vpnbot:
  POST /shm/v1/template/traffic_order, только администратор.

  Строка клиента блокируется до конца запроса: другие списания этого клиента
  ждут, поэтому баланс и прогноз не меняются между проверкой и списанием.
  Вторая копия бота тоже ждёт, а потом получает changed по номеру последнего
  пакета.

  Запрос: user_id, service_id, cost, end_date, settings, basis (последний пакет
  подписки, который видел клиент), reserve_days (0 - запас не нужен).
  Ответ: { result: created | changed | price | no_money | reserve | forecast |
  locked | denied | bad_request, ... }.
#}}
{{ BLOCK order;
   p = request.params;
   IF !user.is_admin; res = { result = 'denied' }; RETURN; END;
   parent = p.settings.parent_user_service_id;
   IF !(p.user_id > 0) || !(p.service_id > 0) || !(p.cost > 0) || !p.end_date || !(parent > 0) || !p.settings.purchase_id || !p.basis.defined || !p.reserve_days.defined;
     res = { result = 'bad_request' }; RETURN;
   END;
   client = user.switch(p.user_id);
   IF !client; res = { result = 'bad_request' }; RETURN; END;
   IF !client.lock('timeout', 10); res = { result = 'locked' }; RETURN; END;

   ids = [];
   FOREACH svc IN services.items; IF svc.settings.traffic_addon; ids.push(svc.service_id); IF svc.service_id == p.service_id; price = svc.cost; END; END; END;
   IF !price.defined; res = { result = 'bad_request' }; RETURN; END;
   newest = 0;
   FOREACH row IN client.services.items(where = { service_id = ids, status = 'ANY' }).pluck('pairs');
     IF row.settings.parent_user_service_id == parent && row.user_service_id > newest; newest = row.user_service_id; END;
   END;
   IF newest != p.basis; res = { result = 'changed', basis = newest }; RETURN; END;
   IF price * 100 != p.cost * 100; res = { result = 'price', cost = price }; RETURN; END;

   balance = client.get_balance;
   reserve = 0;
   IF p.reserve_days > 0;
     plan = client.pays.forecast('days', p.reserve_days);
     IF !plan.items.defined; res = { result = 'forecast' }; RETURN; END;
     FOREACH item IN plan.items; reserve = reserve + item.next.total; END;
   END;
   IF balance < p.cost; res = { result = 'no_money', balance = balance }; RETURN; END;
   IF balance - p.cost < reserve; res = { result = 'reserve', balance = balance, reserve = reserve }; RETURN; END;

   us = client.srv('us').create('service_id', p.service_id, 'cost', p.cost, 'end_date', p.end_date, 'settings', p.settings);
   IF !us; res = { result = 'failed' }; RETURN; END;
   res = { result = 'created', user_service_id = us.id, status = us.get_status };
END }}
{{ PROCESS order }}
{{ toJson(res) }}
