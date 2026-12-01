import { useMemo } from "react";
import { CatalogContext, useCatalog } from "../context/CatalogContext.jsx";
import { OFF_TYPE, OFF_TYPE_ID, isViewer } from "./constants.jsx";
// Everyone sees who is off on every team, the way HR does. The viewer's own reads stay first, so a
// request they can open keeps its full, clickable copy; who_is_off() and team_directory() fill in
// everyone else as view-only bars and name-only people.
export function mergeWhosOff({
  requests = [],
  users = [],
  offRequests = [],
  directory = [],
}) {
  // Viewer accounts take no time off and belong to no team, so they are never on the timeline.
  users = users.filter((u) => !isViewer(u.role));
  const requestIds = new Set(requests.map((r) => r.id)),
    userIds = new Set(users.map((u) => u.id)),
    extraPeople = directory.filter((p) => !userIds.has(p.id));
  return {
    requests: [
      ...requests,
      ...offRequests.filter((r) => !requestIds.has(r.id)),
    ],
    users: extraPeople.length
      ? [...users, ...extraPeople].sort((a, b) =>
          (a.name ?? "").localeCompare(b.name ?? ""),
        )
      : users,
  };
}
// The calendar and dashboard draw names through useCatalog(); this gives their subtree the merged
// people without changing the catalog the rest of the app reads. It also resolves OFF_TYPE_ID,
// the hidden leave type on a Viewer's bars, to a plain gray "Off".
export function WhosOffCatalog({ users, children }) {
  const catalog = useCatalog();
  const value = useMemo(
    () => ({
      ...catalog,
      users,
      userById: (id) => users.find((u) => u.id === id),
      ptoTypeById: (id) =>
        id === OFF_TYPE_ID ? OFF_TYPE : catalog.ptoTypeById(id),
    }),
    [catalog, users],
  );
  return (
    <CatalogContext.Provider value={value}>{children}</CatalogContext.Provider>
  );
}
