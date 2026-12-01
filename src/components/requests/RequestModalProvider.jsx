import React from "react";
import { Modal } from "../ui/Modal.jsx";
import { RequestForm } from "./RequestForm.jsx";
import { useCurrentUser } from "../../context/AuthContext.jsx";
import { isViewer } from "../../utils/constants.jsx";
export const RequestModalContext = React.createContext(null);
export function RequestModalProvider({ children: children }) {
  // A Viewer takes no time off, so nothing opens the request form for them.
  const viewer = isViewer(useCurrentUser()?.role);
  const [t, n] = React.useState({
      open: !1,
      prefill: {},
    }),
    r = React.useCallback(
      (i = {}) =>
        viewer ||
        n({
          open: !0,
          prefill: i,
        }),
      [viewer],
    ),
    s = React.useCallback(
      () =>
        n({
          open: !1,
          prefill: {},
        }),
      [],
    );
  return (
    <RequestModalContext.Provider
      value={{
        openRequest: r,
      }}
    >
      {children}
      <Modal open={t.open} onClose={s} title="Request time off" size="lg">
        <RequestForm prefill={t.prefill} onSubmitted={s} onCancel={s} />
      </Modal>
    </RequestModalContext.Provider>
  );
}
export function useRequestModal() {
  const e = React.useContext(RequestModalContext);
  if (!e)
    throw new Error(
      "useRequestModal must be used within <RequestModalProvider>",
    );
  return e;
}
