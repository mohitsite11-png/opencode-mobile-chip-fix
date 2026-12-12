// Runs inside mac-sim-lease; a local server is paired only to this leased simulator.
import { writeFileSync } from 'node:fs'
const { createTuneServer } = await import(process.env.BENCH_SERVER ?? './tune-server')
const server=createTuneServer({port:4881,phonePort:4882,code:'PERF341',noTailnet:true,noLan:true,capturesDir:'.lab-output/tune-perf/captures',boardConfig:null})
const sim=async(...args:string[])=>{const p=Bun.spawn(['xcrun','simctl',...args],{stdout:'ignore',stderr:'inherit'});if(await p.exited)throw Error(`simctl ${args[0]} failed`)}
let finish!:()=>void
const done=new Promise<void>(resolve=>finish=resolve)
const control=Bun.serve({hostname:'127.0.0.1',port:4883,fetch(req){if(new URL(req.url).pathname==='/done')finish();return new Response('ready')}})
const timer=setTimeout(finish,600000)
let ready = false
try {
  const began = Date.now()
  await sim('terminate',process.env.SIM_UDID!,'ai.opencode.mobilecode').catch(()=>{})
  await sim('install',process.env.SIM_UDID!,process.env.BENCH_APP??'.lab-output/Bench.app')
  await sim('launch',process.env.SIM_UDID!,'ai.opencode.mobilecode','-tuning-enabled','YES','-tuning-playground','transcript','-lab-tuning-perf','YES','-tuning-link','opencode://tune?u=ws://127.0.0.1:4881/phone&c=PERF341')
  const socket=new WebSocket('ws://127.0.0.1:4881/ui')
  await new Promise<void>((resolve,reject)=>{
    const deadline=setTimeout(()=>reject(Error('Pairing timed out')),30000)
    socket.onmessage=e=>{const m=JSON.parse(String(e.data));if(m.state?.phones[0]?.schema.length>100){clearTimeout(deadline);resolve()}}
    socket.onerror=reject
  })
  socket.close()
  ready = true
  if(process.env.BENCH_READY_FIFO)writeFileSync(process.env.BENCH_READY_FIFO,'ready\n')
  await done
  const log=Bun.spawn(['xcrun','simctl','spawn',process.env.SIM_UDID!,'log','show','--info','--debug','--last','10m','--style','ndjson','--predicate','eventMessage BEGINSWITH "tuning_perf"'],{stdout:'pipe',stderr:'ignore'})
  const text = await new Response(log.stdout).text()
  await Bun.write(process.env.BENCH_PHONE_LOG??'.lab-output/tune-perf/phone.ndjson',text.split('\n').filter(line => {
    try { return Date.parse(JSON.parse(line).timestamp) >= began } catch { return false }
  }).join('\n')); await log.exited
} finally {
  if (!ready && process.env.BENCH_READY_FIFO) writeFileSync(process.env.BENCH_READY_FIFO, 'failed\n')
  clearTimeout(timer);control.stop(true);server.stop();await sim('terminate',process.env.SIM_UDID!,'ai.opencode.mobilecode').catch(()=>{})
}
