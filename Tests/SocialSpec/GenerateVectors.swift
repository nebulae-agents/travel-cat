// PUBLIC TEST-ONLY KEYS. Never use these seeds for real identities.
import Foundation
import CryptoKit
func hex(_ d: some Sequence<UInt8>) -> String { d.map { String(format:"%02x", $0) }.joined() }
func hash(_ s: String) -> String { hex(SHA256.hash(data: Data(s.utf8))) }
func canonical(_ b: [String:String]) -> String { String(data: try! JSONSerialization.data(withJSONObject:b, options:[.sortedKeys,.withoutEscapingSlashes]), encoding:.utf8)! }
func id(_ kind: String, _ key: Data) -> String { kind+"1-"+hex(SHA256.hash(data:Data("agentx-\(kind)-v1\n".utf8)+key)) }
var priv: [String:Curve25519.Signing.PrivateKey] = [:]
var identities: [[String:String]] = []
for (i,name) in ["ownerA","ownerB","ownerC","petA","petB","siblingA","replacementB"].enumerated() {
 let seed=Data((0..<32).map { UInt8($0+i*32) }); let key=try! Curve25519.Signing.PrivateKey(rawRepresentation:seed); priv[name]=key
 let pub=key.publicKey.rawRepresentation
 identities.append(["name":name,"seed":hex(seed),"publicKey":hex(pub),"homeID":id("home",pub),"plotID":id("plot",pub),"petID":id("pet",pub)])
}
func pub(_ name:String)->String {hex(priv[name]!.publicKey.rawRepresentation)}
func ident(_ kind:String,_ name:String)->String {id(kind,priv[name]!.publicKey.rawRepresentation)}
func signed(_ b:[String:String],_ name:String)->[String:String] { let raw=canonical(b); return ["block":raw,"signature":hex(try! priv[name]!.signature(for:Data("agentx-social-v1\n".utf8)+Data(raw.utf8)))] }
func cert(_ owner:String,_ pet:String)->[String:String] { ["kind":"pet-certificate","version":"1","home":ident("home",owner),"ownerKey":pub(owner),"pet":ident("pet",pet),"petKey":pub(pet),"notBefore":"100","expires":"2000"] }
var certs:[String:[String:String]]=[:]
for (name,owner,pet) in [("a","ownerA","petA"),("b","ownerB","petB"),("sibling","ownerA","siblingA"),("replacement","ownerB","replacementB")] {certs[name]=signed(cert(owner,pet),owner)}
var bad=cert("ownerA","petA"); bad["pet"]=ident("pet","petB"); certs["wrongPetID"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["home"]=ident("home","ownerB"); certs["wrongHomeID"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["extra"]="x"; certs["unknownField"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["notBefore"]="0100"; certs["leadingZero"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["petKey"]="00"; certs["shortKey"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["version"]="2"; certs["version"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["notBefore"]="3000"; certs["invertedValidity"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["expires"]="999999999999999999999999999"; certs["overflowTime"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["ownerKey"]=pub("ownerA").uppercased(); certs["uppercaseKey"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad.removeValue(forKey:"expires"); certs["missingField"]=signed(bad,"ownerA")
bad=cert("ownerA","petA"); bad["expires"]="400"; certs["shortLived"]=signed(bad,"ownerA")
certs["wrongSigner"]=signed(cert("ownerA","petA"),"ownerB")
certs["petDelegation"]=signed(cert("ownerA","petA"),"petA")
var tamper=certs["a"]!; tamper["block"]=tamper["block"]!.replacingOccurrences(of:"2000",with:"2001"); certs["tamper"]=tamper
var noncanonical=certs["a"]!; noncanonical["block"]=" "+noncanonical["block"]!; certs["whitespace"]=noncanonical
var dup=certs["a"]!; dup["block"]="{\"kind\":\"pet-certificate\","+String(dup["block"]!.dropFirst()); certs["duplicate"]=dup
var edges:[String:String]=[:]
func edge(_ left:String,_ right:String,_ nonce:String)->[String:String] {
 let l=try! JSONSerialization.jsonObject(with:Data(certs[left]!["block"]!.utf8)) as! [String:String]
 let r=try! JSONSerialization.jsonObject(with:Data(certs[right]!["block"]!.utf8)) as! [String:String]
 let pair=l["pet"]! < r["pet"]! ? [(left,l),(right,r)] : [(right,r),(left,l)]
 return ["kind":"friend-edge","version":"1","petA":pair[0].1["pet"]!,"petB":pair[1].1["pet"]!,"certHashA":hash(certs[pair[0].0]!["block"]!),"certHashB":hash(certs[pair[1].0]!["block"]!),"nonce":nonce,"expires":"1500"]
}
edges["ab"]=canonical(edge("a","b","fixture-request-001")); edges["abReplay"]=canonical(edge("a","b","fixture-request-002")); edges["sameHome"]=canonical(edge("a","sibling","fixture-request-003")); edges["replacement"]=canonical(edge("a","replacement","fixture-request-004"))
edges["shortCertificate"]=canonical(edge("shortLived","b","fixture-request-005"))
var malformed=edge("a","b","fixture-request-001"); malformed["extra"]="x"; edges["unknownField"]=canonical(malformed)
malformed=edge("a","b","fixture-request-001"); let oldA=malformed["petA"]!; malformed["petA"]=malformed["petB"]; malformed["petB"]=oldA; edges["unsorted"]=canonical(malformed)
malformed=edge("a","b","fixture-request-001"); malformed["petB"]=malformed["petA"]; edges["samePet"]=canonical(malformed)
malformed=edge("a","b","fixture-request-001"); malformed["certHashA"]=String(repeating:"0",count:64); edges["tamperedCertHash"]=canonical(malformed)
var approvals:[String:[String:String]]=[:]
func approval(_ e:String,_ owner:String,_ pet:String)->[String:String] { ["kind":"friend-approval","version":"1","home":ident("home",owner),"pet":ident("pet",pet),"edgeHash":hash(edges[e]!),"decision":"approve","expires":"1400"] }
for (name,e,owner,pet) in [("a","ab","ownerA","petA"),("b","ab","ownerB","petB"),("sameA","sameHome","ownerA","petA"),("sameSibling","sameHome","ownerA","siblingA"),("shortCertA","shortCertificate","ownerA","petA"),("shortCertB","shortCertificate","ownerB","petB")] { approvals[name]=signed(approval(e,owner,pet),owner) }
approvals["wrongOwner"]=signed(approval("ab","ownerB","petB"),"ownerA")
var ap=approval("ab","ownerB","petB"); ap["expires"]="1600"; approvals["outlivesEdge"]=signed(ap,"ownerB")
ap=approval("ab","ownerB","petB"); ap["expires"]="500"; approvals["expired"]=signed(ap,"ownerB")
ap=approval("ab","ownerB","petB"); ap["decision"]="deny"; approvals["deny"]=signed(ap,"ownerB")
ap=approval("ab","ownerB","petB"); ap.removeValue(forKey:"pet"); approvals["unscoped"]=signed(ap,"ownerB")
var apt=approvals["b"]!; apt["block"]=apt["block"]!.replacingOccurrences(of:"1400",with:"1401"); approvals["tamper"]=apt
var certCases:[[String:Any]]=[]
func cc(_ name:String,_ cert:String="a",_ expected:Bool=false,_ now:Int=500,_ trusted:[String]=["ownerA","ownerB"],_ revoked:[String]=[]) {certCases.append(["name":name,"certificate":cert,"expected":expected,"now":now,"trustedKeys":trusted.map(pub),"revokedPets":revoked.map{ident("pet",$0)}])}
cc("valid", "a",true); cc("not-before-inclusive","a",true,100); cc("before-validity","a",false,99); cc("expiry-exclusive","a",false,2000); cc("untrusted-root","a",false,500,["ownerB"]); cc("revoked-pet","a",false,500,["ownerA"],["petA"])
for name in ["invertedValidity","overflowTime","uppercaseKey","missingField","wrongPetID","wrongHomeID","unknownField","leadingZero","shortKey","version","wrongSigner","petDelegation","tamper","whitespace","duplicate"] {cc(name,name)}
var edgeCases:[[String:Any]]=[]
func ec(_ name:String,_ e:String="ab",_ cs:[String]=["a","b"],_ aps:[String]=["a","b"],_ expected:Bool=false,_ now:Int=500,_ revokedPets:[String]=[],_ denied:Bool=false,_ revokedEdge:Bool=false) {edgeCases.append(["name":name,"edge":e,"certificates":cs,"approvals":aps,"expected":expected,"now":now,"revokedPets":revokedPets.map{ident("pet",$0)},"denied":denied,"revokedEdge":revokedEdge])}
ec("bilateral-active","ab",["a","b"],["a","b"],true); ec("duplicate-delivery-idempotent","ab",["a","b"],["a","b"],true)
ec("missing-second","ab",["a","b"],["a"]); ec("missing-first","ab",["a","b"],["b"]); ec("no-approvals","ab",["a","b"],[])
for name in ["wrongOwner","outlivesEdge","expired","deny","unscoped","tamper"] {ec(name,"ab",["a","b"],["a",name])}
ec("edge-expired","ab",["a","b"],["a","b"],false,1500); ec("approval-expiry-exclusive","ab",["a","b"],["a","b"],false,1400); ec("certificate-and-edge-expired","ab",["a","b"],["a","b"],false,2000)
ec("short-certificate-before-expiry","shortCertificate",["shortLived","b"],["shortCertA","shortCertB"],true,399)
ec("certificate-expired-edge-approvals-valid","shortCertificate",["shortLived","b"],["shortCertA","shortCertB"],false,400)
ec("pet-revoked","ab",["a","b"],["a","b"],false,500,["petB"]); ec("durable-denial","ab",["a","b"],["a","b"],false,500,[],true); ec("durable-revocation","ab",["a","b"],["a","b"],false,500,[],false,true)
for name in ["unknownField","unsorted","samePet","tamperedCertHash"] {ec(name,name)}
ec("cross-edge-replay","abReplay"); ec("certificate-replaced","ab",["a","replacement"]); ec("replacement-pet-no-inheritance","replacement",["a","replacement"])
ec("same-home-two-approvals","sameHome",["a","sibling"],["sameA","sameSibling"],true); ec("same-home-single-approval","sameHome",["a","sibling"],["sameA"]); ec("same-home-reused-approval","sameHome",["a","sibling"],["sameA","sameA"])
let base=["galaxy","system","planet","country","region","city",ident("plot","ownerA"),"door","nest"]
var distances:[[String:Any]]=[]
for (index,seconds) in [(8,0),(7,0),(6,3600),(5,10800),(4,28800),(3,86400),(2,172800),(1,172800),(0,172800)] {var other=base; other[index]=index==6 ? ident("plot","ownerB") : "other"; distances.append(["name":"different-layer-\(index)","a":base,"b":other,"expected":seconds])}
distances.append(["name":"identical","a":base,"b":base,"expected":0])
var invalid:[[String]]=[Array(base.dropLast()),base+["extra"]]
for value in ["", "\n", "城市", String(repeating:"x",count:129)] {var a=base;a[0]=value;invalid.append(a)}
for value in ["plot1-abc","plot1-"+String(repeating:"A",count:64),"plot2-"+String(repeating:"a",count:64)] {var a=base;a[6]=value;invalid.append(a)}
let fixture:[String:Any] = ["warning":"PUBLIC TEST-ONLY SEEDS; NEVER USE FOR REAL IDENTITIES", "identities":identities,"certificates":certs,"edges":edges,"edgeHashes":edges.mapValues(hash),"approvals":approvals,"certificateCases":certCases,"edgeCases":edgeCases,"distanceCases":distances,"invalidAddresses":invalid,"generatedDistanceExpectedByFirstDifference":[172800,172800,172800,86400,28800,10800,3600,0,0]]
let data=try! JSONSerialization.data(withJSONObject:fixture,options:[.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]); try! data.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
