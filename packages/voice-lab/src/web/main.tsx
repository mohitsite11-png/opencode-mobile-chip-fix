import { createRoot } from "react-dom/client"
import { App } from "./App.tsx"
import { Lab } from "./lab.ts"

const lab = new Lab()
;(window as any).lab = lab
void lab.init()
createRoot(document.getElementById("root")!).render(<App lab={lab} />)
