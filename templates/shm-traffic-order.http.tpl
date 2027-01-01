{{#
  traffic_order - заказ пакета трафика одной транзакцией. Вызывает vpnbot:
  POST /shm/v1/template/traffic_order, только администратор.

  Блокируются две строки: учётной записи бота и клиента. Первая не даёт
  изменить документ бота, пока идёт заказ: после ответа «автодокупка выключена»
  списаний не будет. Вторая держит баланс: другие списания клиента ждут.

  Заказ исполняется, только если он записан в документе бота как текущий
  (pending). Задержавшийся запрос, который бот уже признал потерянным, получит
  stale.

  Запрос: document, user_id, service_id, cost, end_date, settings, basis
  (последний пакет подписки, который видел клиент), closes_at (секунды, после
  которых продажа закрыта), reserve_days (0 - запас не нужен).
  Ответ: { result: created | stale | auto_off | closed | parent | changed |
  price | no_money | reserve | forecast | locked | denied | bad_request, ... }.
#}}
{{ BLOCK order;
   p = request.params;
   IF !user.is_admin; res = { result = 'denied' }; RETURN; END;
   parent = p.settings.parent_user_service_id;
   IF !p.document.match('^vpnbot_auto_[a-z0-9]+$') || !(p.closes_at > 0) || !(p.settings.addon_bytes > 0) || !p.settings.period_ends_at || !(p.user_id > 0) || !(p.service_id > 0) || !(p.cost > 0) || !p.end_date || !(parent > 0) || !p.settings.purchase_id || !p.basis.defined || !p.reserve_days.defined;
     res = { result = 'bad_request' }; RETURN;
   END;
   IF !user.lock('timeout', 10); res = { result = 'locked' }; RETURN; END;
   doc = storage.load(p.document); IF doc; doc = fromJson(doc); END;
   entry = doc.data.$parent;
   IF !entry || entry.user != p.user_id || entry.pending.purchase_id != p.settings.purchase_id; res = { result = 'stale' }; RETURN; END;
   IF !entry.manual && !(entry.max >= entry.packs); res = { result = 'auto_off' }; RETURN; END;
   USE date;
   IF date.now >= p.closes_at; res = { result = 'closed' }; RETURN; END;

   client = user.switch(p.user_id);
   IF !client; res = { result = 'bad_request' }; RETURN; END;
   IF !client.lock('timeout', 10); res = { result = 'locked' }; RETURN; END;

   sub = client.srv('us', '_id', parent);
   IF !sub || sub.get_user_id != p.user_id || sub.get_status != 'ACTIVE'; res = { result = 'parent' }; RETURN; END;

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
     FOREACH item IN plan.items;
       IF !item.next.total.match('^\d+(\.\d+)?$'); res = { result = 'forecast' }; RETURN; END;
       reserve = reserve + item.next.total;
     END;
   END;
   IF balance < p.cost; res = { result = 'no_money', balance = balance }; RETURN; END;
   IF balance - p.cost < reserve; res = { result = 'reserve', balance = balance, reserve = reserve }; RETURN; END;

   us = client.srv('us').create('service_id', p.service_id, 'cost', p.cost, 'end_date', p.end_date, 'settings', p.settings);
   IF !us; res = { result = 'failed' }; RETURN; END;
   res = { result = 'created', user_service_id = us.id, status = us.get_status };
END }}
{{ PROCESS order }}
{{ toJson(res) }}
