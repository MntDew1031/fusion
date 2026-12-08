# Disposable loopback Anthropic fixture. No account or real inference.
import http.server,json,pathlib,sys,time
root=pathlib.Path(sys.argv[1]); calls=int(sys.argv[2]); requests=[]
class Handler(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def do_POST(self):
  size=int(self.headers.get('Content-Length','0'))
  if not 0<size<=16*1024*1024:self.send_error(413);return
  raw=self.rfile.read(size);body=json.loads(raw)
  index=len(requests);(root/f'http-{index}.json').write_bytes(raw)
  requests.append({'path':self.path,'bytes':size,'file':f'http-{index}.json'})
  (root/'requests.json').write_text(json.dumps(requests))
  if 'count_tokens' in self.path:
   payload=b'{"input_tokens":1}';kind='application/json'
  else:
   n=sum('count_tokens' not in x['path'] for x in requests)
   if n>calls+1:self.send_error(500);return
   message={'id':f'msg_native_{n}','type':'message','role':'assistant','content':[],'model':'claude-sonnet-4-6','stop_reason':None,'stop_sequence':None,'usage':{'input_tokens':1,'output_tokens':0}}
   if n<=calls:
    block={'type':'tool_use','id':f'toolu_native_{n}','name':'mcp__fusion__readFile','input':{}}
    delta={'type':'input_json_delta','partial_json':'{"path":"fixture.txt"}'};reason='tool_use'
   else:
    block={'type':'text','text':''};delta={'type':'text_delta','text':'Native Swift transfer complete.'};reason='end_turn'
   events=[('message_start',{'type':'message_start','message':message}),('content_block_start',{'type':'content_block_start','index':0,'content_block':block}),('content_block_delta',{'type':'content_block_delta','index':0,'delta':delta}),('content_block_stop',{'type':'content_block_stop','index':0}),('message_delta',{'type':'message_delta','delta':{'stop_reason':reason,'stop_sequence':None},'usage':{'output_tokens':6}}),('message_stop',{'type':'message_stop'})]
   payload=''.join('event: '+key+'\ndata: '+json.dumps(value)+'\n\n' for key,value in events).encode();kind='text/event-stream'
  self.send_response(200);self.send_header('Content-Type',kind);self.send_header('Content-Length',str(len(payload)));self.end_headers();self.wfile.write(payload)
server=http.server.HTTPServer(('127.0.0.1',0),Handler);server.timeout=.1
(root/'port').write_text(str(server.server_port));deadline=time.monotonic()+90
while time.monotonic()<deadline and not (root/'stop-server').exists():server.handle_request()
server.server_close()
