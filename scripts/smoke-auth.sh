#!/usr/bin/env bash
set -euo pipefail

export POSTGRES_PASSWORD="aurelia-smoke-password"
export COOKIE_SECURE=false
export CSRF_ALLOWED_ORIGINS=http://localhost:8088

# Use a disposable Compose project so cleanup cannot remove the developer's default AURELIA volumes.
export COMPOSE_PROJECT_NAME="aurelia-smoke-${BASHPID}"
if [[ ! "$COMPOSE_PROJECT_NAME" =~ ^aurelia-smoke-[0-9]+$ ]]; then
  echo "Refusing to run smoke cleanup with a non-isolated Compose project name." >&2
  exit 1
fi
readonly COMPOSE_PROJECT_NAME

tmp_dir="$(mktemp -d)"
cleanup() {
  docker compose down -v --remove-orphans || true
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

docker compose up -d --build db api gateway

ready=0
for _ in $(seq 1 60); do
  if curl -fsS http://localhost:8088/api/menu/items >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if [ "$ready" -ne 1 ]; then
  docker compose logs
  echo "API did not become ready through the gateway" >&2
  exit 1
fi

export AURELIA_ADMIN_USERNAME=owner
export AURELIA_ADMIN_PASSWORD="aurelia-owner-password-123"
docker compose exec -T \
  -e "AURELIA_ADMIN_USERNAME=$AURELIA_ADMIN_USERNAME" \
  -e "AURELIA_ADMIN_PASSWORD=$AURELIA_ADMIN_PASSWORD" \
  api aurelia-api bootstrap-owner
unset AURELIA_ADMIN_USERNAME AURELIA_ADMIN_PASSWORD

curl -fsS \
  -c "$tmp_dir/owner.cookies" \
  -H "Content-Type: application/json" \
  -H "Origin: http://localhost:8088" \
  -d '{"username":"owner","password":"aurelia-owner-password-123"}' \
  http://localhost:8088/api/auth/login > "$tmp_dir/owner-login.json"

curl -fsS -b "$tmp_dir/owner.cookies" \
  http://localhost:8088/api/auth/me > "$tmp_dir/owner-me.json"
grep -q '"role":"owner"' "$tmp_dir/owner-me.json"

failed_login_status="$(curl -sS -o "$tmp_dir/failed-login.json" -w '%{http_code}' \
  -H "Content-Type: application/json" \
  -H "Origin: http://localhost:8088" \
  -d '{"username":"intruder_01","password":"incorrect-password"}' \
  http://localhost:8088/api/auth/login)"
if [ "$failed_login_status" != "401" ]; then
  echo "Invalid staff credentials should return HTTP 401; received HTTP $failed_login_status" >&2
  exit 1
fi

curl -fsS -b "$tmp_dir/owner.cookies" \
  http://localhost:8088/api/admin/audit?limit=50 > "$tmp_dir/audit.json"
grep -q '"event_type":"staff_login_failed"' "$tmp_dir/audit.json"
grep -q '"attempted_username":"intruder_01"' "$tmp_dir/audit.json"

item_id="$(docker compose exec -T db psql -U aurelia -d aurelia -Atq \
  -c "INSERT INTO menu_items (name, price_minor, available) VALUES ('Smoke Meal', 1250, TRUE) RETURNING id;")"

curl -fsS \
  -H "Content-Type: application/json" \
  -H "Origin: http://localhost:8088" \
  -d "{\"customer_name\":\"Smoke Test\",\"items\":[{\"menu_item_id\":$item_id,\"quantity\":2}]}" \
  http://localhost:8088/api/orders > "$tmp_dir/order.json"
grep -q '"total_minor":2500' "$tmp_dir/order.json"
order_id="$(jq -r .id "$tmp_dir/order.json")"

curl -fsS -b "$tmp_dir/owner.cookies" \
  http://localhost:8088/api/admin/orders > "$tmp_dir/admin-orders.json"
grep -q '"customer_name":"Smoke Test"' "$tmp_dir/admin-orders.json"

export AURELIA_STAFF_USERNAME=chef
export AURELIA_STAFF_PASSWORD="aurelia-chef-password-123"
export AURELIA_STAFF_ROLE=chef
docker compose exec -T \
  -e "AURELIA_STAFF_USERNAME=$AURELIA_STAFF_USERNAME" \
  -e "AURELIA_STAFF_PASSWORD=$AURELIA_STAFF_PASSWORD" \
  -e "AURELIA_STAFF_ROLE=$AURELIA_STAFF_ROLE" \
  api aurelia-api create-staff
unset AURELIA_STAFF_USERNAME AURELIA_STAFF_PASSWORD AURELIA_STAFF_ROLE

curl -fsS \
  -c "$tmp_dir/chef.cookies" \
  -H "Content-Type: application/json" \
  -H "Origin: http://localhost:8088" \
  -d '{"username":"chef","password":"aurelia-chef-password-123"}' \
  http://localhost:8088/api/auth/login > "$tmp_dir/chef-login.json"

curl -fsS -b "$tmp_dir/chef.cookies" \
  http://localhost:8088/api/kitchen/orders > "$tmp_dir/kitchen-orders.json"
grep -q '"customer_name":"Smoke Test"' "$tmp_dir/kitchen-orders.json"

for next_status in accepted preparing ready; do
  curl -fsS \
    -b "$tmp_dir/chef.cookies" \
    -H "Content-Type: application/json" \
    -H "Origin: http://localhost:8088" \
    -d "{\"status\":\"$next_status\"}" \
    "http://localhost:8088/api/orders/$order_id/status" > "$tmp_dir/status-$next_status.json"
  grep -q "\"status\":\"$next_status\"" "$tmp_dir/status-$next_status.json"
done

export AURELIA_STAFF_USERNAME=waiter
export AURELIA_STAFF_PASSWORD="aurelia-waiter-password-123"
export AURELIA_STAFF_ROLE=waiter
docker compose exec -T \
  -e "AURELIA_STAFF_USERNAME=$AURELIA_STAFF_USERNAME" \
  -e "AURELIA_STAFF_PASSWORD=$AURELIA_STAFF_PASSWORD" \
  -e "AURELIA_STAFF_ROLE=$AURELIA_STAFF_ROLE" \
  api aurelia-api create-staff
unset AURELIA_STAFF_USERNAME AURELIA_STAFF_PASSWORD AURELIA_STAFF_ROLE

curl -fsS \
  -c "$tmp_dir/waiter.cookies" \
  -H "Content-Type: application/json" \
  -H "Origin: http://localhost:8088" \
  -d '{"username":"waiter","password":"aurelia-waiter-password-123"}' \
  http://localhost:8088/api/auth/login > "$tmp_dir/waiter-login.json"

curl -fsS \
  -b "$tmp_dir/waiter.cookies" \
  -H "Content-Type: application/json" \
  -H "Origin: http://localhost:8088" \
  -d '{"status":"completed"}' \
  "http://localhost:8088/api/orders/$order_id/status" > "$tmp_dir/status-completed.json"
grep -q '"status":"completed"' "$tmp_dir/status-completed.json"

invalid_transition_status="$(curl -sS -o "$tmp_dir/invalid-transition.json" -w '%{http_code}' \
  -b "$tmp_dir/owner.cookies" \
  -H "Content-Type: application/json" \
  -H "Origin: http://localhost:8088" \
  -d '{"status":"preparing"}' \
  "http://localhost:8088/api/orders/$order_id/status")"
if [ "$invalid_transition_status" != "409" ]; then
  echo "Completed order must not move back to preparing; received HTTP $invalid_transition_status" >&2
  exit 1
fi

admin_status="$(curl -sS -o "$tmp_dir/chef-admin.json" -w '%{http_code}' \
  -b "$tmp_dir/chef.cookies" http://localhost:8088/api/admin/orders)"
if [ "$admin_status" != "403" ]; then
  echo "Chef role should be forbidden from admin orders; received HTTP $admin_status" >&2
  exit 1
fi

audit_status="$(curl -sS -o "$tmp_dir/chef-audit.json" -w '%{http_code}' \
  -b "$tmp_dir/chef.cookies" http://localhost:8088/api/admin/audit)"
if [ "$audit_status" != "403" ]; then
  echo "Chef role should be forbidden from audit records; received HTTP $audit_status" >&2
  exit 1
fi


# Exercise session-bound tenant selection through the real gateway and PostgreSQL.
multi_manager_password="aurelia-multi-manager-password-123"
export AURELIA_STAFF_USERNAME=multi_manager
export AURELIA_STAFF_PASSWORD="$multi_manager_password"
export AURELIA_STAFF_ROLE=manager
docker compose exec -T \
  -e "AURELIA_STAFF_USERNAME=$AURELIA_STAFF_USERNAME" \
  -e "AURELIA_STAFF_PASSWORD=$AURELIA_STAFF_PASSWORD" \
  -e "AURELIA_STAFF_ROLE=$AURELIA_STAFF_ROLE" \
  api aurelia-api create-staff
unset AURELIA_STAFF_USERNAME AURELIA_STAFF_PASSWORD AURELIA_STAFF_ROLE

tenant_one_id="$(docker compose exec -T db psql -U aurelia -d aurelia -Atq \
  -c "INSERT INTO restaurants (slug, name, status) VALUES ('smoke-tenant-one', 'Smoke Tenant One', 'active') RETURNING id;")"
tenant_two_id="$(docker compose exec -T db psql -U aurelia -d aurelia -Atq \
  -c "INSERT INTO restaurants (slug, name, status) VALUES ('smoke-tenant-two', 'Smoke Tenant Two', 'active') RETURNING id;")"
multi_manager_id="$(docker compose exec -T db psql -U aurelia -d aurelia -Atq \
  -c "SELECT id FROM staff_users WHERE username = 'multi_manager';")"
docker compose exec -T db psql -U aurelia -d aurelia -v ON_ERROR_STOP=1 \
  -c "INSERT INTO restaurant_staff_memberships (restaurant_id, staff_user_id, role, is_active) VALUES ($tenant_one_id, $multi_manager_id, 'manager', TRUE), ($tenant_two_id, $multi_manager_id, 'manager', TRUE);"

tenant_one_item_id="$(docker compose exec -T db psql -U aurelia -d aurelia -Atq \
  -c "INSERT INTO menu_items (restaurant_id, name, price_minor, available) VALUES ($tenant_one_id, 'Smoke Tenant One Meal', 1000, TRUE) RETURNING id;")"
tenant_two_item_id="$(docker compose exec -T db psql -U aurelia -d aurelia -Atq \
  -c "INSERT INTO menu_items (restaurant_id, name, price_minor, available) VALUES ($tenant_two_id, 'Smoke Tenant Two Meal', 2000, TRUE) RETURNING id;")"

curl -fsS -H "Content-Type: application/json" \
  -d "{\"customer_name\":\"Smoke Tenant One Customer\",\"items\":[{\"menu_item_id\":$tenant_one_item_id,\"quantity\":1}]}" \
  http://localhost:8088/api/orders > "$tmp_dir/tenant-one-order.json"
tenant_one_order_id="$(jq -r .id "$tmp_dir/tenant-one-order.json")"
curl -fsS -H "Content-Type: application/json" \
  -d "{\"customer_name\":\"Smoke Tenant Two Customer\",\"items\":[{\"menu_item_id\":$tenant_two_item_id,\"quantity\":1}]}" \
  http://localhost:8088/api/orders > "$tmp_dir/tenant-two-order.json"
tenant_two_order_id="$(jq -r .id "$tmp_dir/tenant-two-order.json")"

curl -fsS -c "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" \
  -H "Origin: http://localhost:8088" \
  -d "{\"username\":\"multi_manager\",\"password\":\"$multi_manager_password\"}" \
  http://localhost:8088/api/auth/login > "$tmp_dir/multi-manager-login.json"
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/auth/me > "$tmp_dir/multi-manager-me.json"
jq -e '.selected_restaurant_id == null' "$tmp_dir/multi-manager-me.json" >/dev/null
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/auth/restaurants > "$tmp_dir/multi-manager-restaurants.json"
jq -e --argjson one "$tenant_one_id" --argjson two "$tenant_two_id" \
  '.restaurants | map(.id) as $ids | ($ids | index($one)) != null and ($ids | index($two)) != null' \
  "$tmp_dir/multi-manager-restaurants.json" >/dev/null

unselected_orders_status="$(curl -sS -o "$tmp_dir/unselected-orders.json" -w '%{http_code}' \
  -b "$tmp_dir/multi-manager.cookies" http://localhost:8088/api/admin/orders)"
if [ "$unselected_orders_status" != "409" ]; then
  echo "Multi-restaurant staff must select a tenant before listing orders; received HTTP $unselected_orders_status" >&2
  exit 1
fi

curl -fsS -X PUT -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d "{\"restaurant_id\":$tenant_one_id}" \
  http://localhost:8088/api/auth/restaurant | \
  jq -e --argjson id "$tenant_one_id" '.restaurant_id == $id' >/dev/null
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/admin/orders > "$tmp_dir/tenant-one-orders.json"
jq -e --arg one "Smoke Tenant One Customer" --arg two "Smoke Tenant Two Customer" \
  'any(.[]; .customer_name == $one) and all(.[]; .customer_name != $two)' \
  "$tmp_dir/tenant-one-orders.json" >/dev/null

# Verify staff menu CRUD is isolated to the selected restaurant.
tenant_one_category_status="$(curl -sS -o "$tmp_dir/tenant-one-category.json" -w '%{http_code}' \
  -X POST -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d '{"name":"Smoke Tenant One Category"}' \
  http://localhost:8088/api/restaurant/menu/categories)"
if [ "$tenant_one_category_status" != "201" ]; then
  echo "Creating a category in the selected tenant should return HTTP 201; received $tenant_one_category_status" >&2
  exit 1
fi
tenant_one_category_id="$(jq -er .id "$tmp_dir/tenant-one-category.json")"
jq -e --argjson tenant "$tenant_one_id" --argjson category "$tenant_one_category_id" \
  '.restaurant_id == $tenant and .id == $category and .name == "Smoke Tenant One Category"' \
  "$tmp_dir/tenant-one-category.json" >/dev/null

tenant_one_menu_item_status="$(curl -sS -o "$tmp_dir/tenant-one-menu-item.json" -w '%{http_code}' \
  -X POST -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d "$(jq -cn --argjson category "$tenant_one_category_id" '{name:"Smoke Tenant One Managed Meal", description:"Tenant-scoped menu smoke test", category_id:$category, price_minor:1234, available:true}')" \
  http://localhost:8088/api/restaurant/menu/items)"
if [ "$tenant_one_menu_item_status" != "201" ]; then
  echo "Creating a menu item in the selected tenant should return HTTP 201; received $tenant_one_menu_item_status" >&2
  exit 1
fi
tenant_one_menu_item_id="$(jq -er .id "$tmp_dir/tenant-one-menu-item.json")"
jq -e --argjson tenant "$tenant_one_id" --argjson category "$tenant_one_category_id" \
  '.restaurant_id == $tenant and .category_id == $category and .name == "Smoke Tenant One Managed Meal"' \
  "$tmp_dir/tenant-one-menu-item.json" >/dev/null

curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/restaurant/menu/categories > "$tmp_dir/tenant-one-menu-categories.json"
jq -e --argjson tenant "$tenant_one_id" --argjson category "$tenant_one_category_id" \
  'all(.[]; .restaurant_id == $tenant) and any(.[]; .id == $category)' \
  "$tmp_dir/tenant-one-menu-categories.json" >/dev/null
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/restaurant/menu/items > "$tmp_dir/tenant-one-menu-items.json"
jq -e --argjson tenant "$tenant_one_id" --argjson own "$tenant_one_menu_item_id" --argjson foreign "$tenant_two_item_id" \
  'all(.[]; .restaurant_id == $tenant) and any(.[]; .id == $own) and all(.[]; .id != $foreign)' \
  "$tmp_dir/tenant-one-menu-items.json" >/dev/null

foreign_menu_update_status="$(curl -sS -o "$tmp_dir/foreign-menu-update.json" -w '%{http_code}' \
  -X PUT -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d '{"name":"Foreign Item Mutation","description":"must not update","category_id":null,"price_minor":9999,"available":true}' \
  "http://localhost:8088/api/restaurant/menu/items/$tenant_two_item_id")"
if [ "$foreign_menu_update_status" != "404" ]; then
  echo "Updating another tenant's menu item should return HTTP 404; received $foreign_menu_update_status" >&2
  exit 1
fi
foreign_menu_delete_status="$(curl -sS -o "$tmp_dir/foreign-menu-delete.json" -w '%{http_code}' \
  -X DELETE -b "$tmp_dir/multi-manager.cookies" \
  -H "Origin: http://localhost:8088" \
  "http://localhost:8088/api/restaurant/menu/items/$tenant_two_item_id")"
if [ "$foreign_menu_delete_status" != "404" ]; then
  echo "Deleting another tenant's menu item should return HTTP 404; received $foreign_menu_delete_status" >&2
  exit 1
fi
foreign_menu_availability_status="$(curl -sS -o "$tmp_dir/foreign-menu-availability.json" -w '%{http_code}' \
  -X PATCH -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d '{"available":false}' \
  "http://localhost:8088/api/restaurant/menu/items/$tenant_two_item_id/availability")"
if [ "$foreign_menu_availability_status" != "404" ]; then
  echo "Changing another tenant's menu item availability should return HTTP 404; received $foreign_menu_availability_status" >&2
  exit 1
fi

foreign_order_status="$(curl -sS -o "$tmp_dir/foreign-order.json" -w '%{http_code}' \
  -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d '{"status":"accepted"}' \
  "http://localhost:8088/api/orders/$tenant_two_order_id/status")"
if [ "$foreign_order_status" != "403" ]; then
  echo "A selected tenant must not mutate another tenant's order; received HTTP $foreign_order_status" >&2
  exit 1
fi

curl -fsS -X PUT -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d "{\"restaurant_id\":$tenant_two_id}" \
  http://localhost:8088/api/auth/restaurant | \
  jq -e --argjson id "$tenant_two_id" '.restaurant_id == $id' >/dev/null
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/admin/orders > "$tmp_dir/tenant-two-orders.json"
jq -e --arg one "Smoke Tenant One Customer" --arg two "Smoke Tenant Two Customer" \
  'any(.[]; .customer_name == $two) and all(.[]; .customer_name != $one)' \
  "$tmp_dir/tenant-two-orders.json" >/dev/null

# Verify menu reads and category mutations remain scoped after switching tenants.
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/restaurant/menu/categories > "$tmp_dir/tenant-two-menu-categories.json"
jq -e 'length == 0' "$tmp_dir/tenant-two-menu-categories.json" >/dev/null
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/restaurant/menu/items > "$tmp_dir/tenant-two-menu-items.json"
jq -e --argjson tenant "$tenant_two_id" --argjson own "$tenant_two_item_id" --argjson foreign "$tenant_one_menu_item_id" \
  'all(.[]; .restaurant_id == $tenant) and any(.[]; .id == $own) and all(.[]; .id != $foreign)' \
  "$tmp_dir/tenant-two-menu-items.json" >/dev/null

tenant_two_category_status="$(curl -sS -o "$tmp_dir/tenant-two-category.json" -w '%{http_code}' \
  -X POST -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d '{"name":"Smoke Tenant Two Category"}' \
  http://localhost:8088/api/restaurant/menu/categories)"
if [ "$tenant_two_category_status" != "201" ]; then
  echo "Creating a category in the second tenant should return HTTP 201; received $tenant_two_category_status" >&2
  exit 1
fi
tenant_two_category_id="$(jq -er .id "$tmp_dir/tenant-two-category.json")"
jq -e --argjson tenant "$tenant_two_id" --argjson category "$tenant_two_category_id" \
  '.restaurant_id == $tenant and .id == $category' "$tmp_dir/tenant-two-category.json" >/dev/null

foreign_category_delete_status="$(curl -sS -o "$tmp_dir/foreign-category-delete.json" -w '%{http_code}' \
  -X DELETE -b "$tmp_dir/multi-manager.cookies" \
  -H "Origin: http://localhost:8088" \
  "http://localhost:8088/api/restaurant/menu/categories/$tenant_one_category_id")"
if [ "$foreign_category_delete_status" != "404" ]; then
  echo "Deleting another tenant's menu category should return HTTP 404; received $foreign_category_delete_status" >&2
  exit 1
fi

foreign_category_assignment_status="$(curl -sS -o "$tmp_dir/foreign-category-assignment.json" -w '%{http_code}' \
  -X POST -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d "$(jq -cn --argjson category "$tenant_one_category_id" '{name:"Foreign Category Probe", description:"must be rejected", category_id:$category, price_minor:777, available:true}')" \
  http://localhost:8088/api/restaurant/menu/items)"
if [ "$foreign_category_assignment_status" != "400" ]; then
  echo "Assigning another tenant's category should return HTTP 400; received $foreign_category_assignment_status" >&2
  exit 1
fi

curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/restaurant/menu/categories > "$tmp_dir/tenant-two-menu-categories-after-denial.json"
jq -e --argjson tenant "$tenant_two_id" --argjson category "$tenant_two_category_id" --argjson foreign "$tenant_one_category_id" \
  'all(.[]; .restaurant_id == $tenant) and any(.[]; .id == $category) and all(.[]; .id != $foreign)' \
  "$tmp_dir/tenant-two-menu-categories-after-denial.json" >/dev/null
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/restaurant/menu/items > "$tmp_dir/tenant-two-menu-items-after-denial.json"
jq -e --argjson tenant "$tenant_two_id" --argjson own "$tenant_two_item_id" \
  'all(.[]; .restaurant_id == $tenant) and any(.[]; .id == $own) and all(.[]; .name != "Foreign Category Probe")' \
  "$tmp_dir/tenant-two-menu-items-after-denial.json" >/dev/null

curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/auth/me > "$tmp_dir/multi-manager-selected-me.json"
jq -e --argjson id "$tenant_two_id" '.selected_restaurant_id == $id' \
  "$tmp_dir/multi-manager-selected-me.json" >/dev/null

# Reject a tenant outside the manager's memberships without changing the session.
invalid_selection_status="$(curl -sS -o "$tmp_dir/invalid-tenant-selection.json" -w '%{http_code}' \
  -X PUT -b "$tmp_dir/multi-manager.cookies" \
  -H "Content-Type: application/json" -H "Origin: http://localhost:8088" \
  -d '{"restaurant_id":999999999}' http://localhost:8088/api/auth/restaurant)"
if [ "$invalid_selection_status" != "403" ]; then
  echo "Selecting a non-member restaurant should return HTTP 403; received HTTP $invalid_selection_status" >&2
  exit 1
fi
curl -fsS -b "$tmp_dir/multi-manager.cookies" \
  http://localhost:8088/api/auth/me > "$tmp_dir/multi-manager-after-denial.json"
jq -e --argjson id "$tenant_two_id" '.selected_restaurant_id == $id' \
  "$tmp_dir/multi-manager-after-denial.json" >/dev/null

logout_status="$(curl -sS -o /dev/null -w '%{http_code}' \
  -b "$tmp_dir/owner.cookies" -c "$tmp_dir/owner.cookies" \
  -H "Origin: http://localhost:8088" \
  -X POST http://localhost:8088/api/auth/logout)"
if [ "$logout_status" != "204" ]; then
  echo "Expected logout HTTP 204; received HTTP $logout_status" >&2
  exit 1
fi

revoked_status="$(curl -sS -o "$tmp_dir/revoked.json" -w '%{http_code}' \
  -b "$tmp_dir/owner.cookies" http://localhost:8088/api/auth/me)"
if [ "$revoked_status" != "401" ]; then
  echo "Revoked owner session should return HTTP 401; received HTTP $revoked_status" >&2
  exit 1
fi

echo "AURELIA Docker smoke test passed."
