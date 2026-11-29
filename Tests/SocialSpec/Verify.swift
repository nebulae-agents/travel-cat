// Offline test reference only. Not a product parser or public API.
import Foundation
import CryptoKit
struct Signed: Decodable { let block:String; let signature:String }
struct Identity: Decodable { let name,seed,publicKey,homeID,plotID,petID:String }
struct CertificateCase: Decodable { let name,certificate:String; let expected:Bool; let now:Int; let trustedKeys,revokedPets:[String] }
struct EdgeCase: Decodable { let name,edge:String; let certificates,approvals,revokedPets:[String]; let expected,denied,revokedEdge:Bool; let now:Int }
struct DistanceCase: Decodable { let name:String; let a,b:[String]; let expected:Int }
struct Fixture: Decodable {
 let identities:[Identity]; let certificates,approvals:[String:Signed]; let edges,edgeHashes:[String:String]
 let certificateCases:[CertificateCase]; let edgeCases:[EdgeCase]; let distanceCases:[DistanceCase]
 let invalidAddresses:[[String]]; let generatedDistanceExpectedByFirstDifference:[Int]
}
enum Invalid: Error { case rejected }
func require(_ b:Bool) throws { if !b {throw Invalid.rejected} }
func hex(_ bytes: some Sequence<UInt8>)->String {bytes.map{String(format:"%02x",$0)}.joined()}
func unhex(_ s:String,_ count:Int)throws->Data {
 try require(s.utf8.count==count*2 && s.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)})
 let a=Array(s.utf8); return Data(stride(from:0,to:a.count,by:2).map {i in UInt8(String(bytes:a[i...i+1],encoding:.utf8)!,radix:16)!})
}
func hash(_ s:String)->String {hex(SHA256.hash(data:Data(s.utf8)))}
func derive(_ kind:String,_ key:Data)->String {kind+"1-"+hex(SHA256.hash(data:Data("agentx-\(kind)-v1\n".utf8)+key))}
func quote(_ s:String)->String {"\""+s.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"\"",with:"\\\"")+"\""}
func canonical(_ b:[String:String])->String {"{"+b.keys.sorted().map{quote($0)+":"+quote(b[$0]!)}.joined(separator:",")+"}"}
func parse(_ raw:String,_ fields:Set<String>,_ kind:String)throws->[String:String] {
 let object=try JSONSerialization.jsonObject(with:Data(raw.utf8))
 guard let b=object as? [String:String] else {throw Invalid.rejected}
 try require(Set(b.keys)==fields && b["kind"]==kind && b["version"]=="1")
 try require(b.allSatisfy {key,value in [key,value].allSatisfy {$0.utf8.allSatisfy{(32...126).contains($0)}}})
 // Byte equality also rejects duplicate fields, whitespace, alternate escaping,
 // key order, BOM, and trailing newline. Do not verify a normalized substitute.
 try require(canonical(b)==raw)
 return b
}
func seconds(_ s:String)throws->Int {
 try require(!s.isEmpty && s.utf8.allSatisfy{(48...57).contains($0)} && (s=="0" || s.first != "0"))
 guard let n=Int(s) else {throw Invalid.rejected}; return n
}
func verifySignature(_ signed:Signed,_ key:String)throws {
 let pub=try Curve25519.Signing.PublicKey(rawRepresentation:unhex(key,32))
 try require(pub.isValidSignature(try unhex(signed.signature,64),for:Data("agentx-social-v1\n".utf8)+Data(signed.block.utf8)))
}
let certFields:Set<String>=["kind","version","home","ownerKey","pet","petKey","notBefore","expires"]
let edgeFields:Set<String>=["kind","version","petA","petB","certHashA","certHashB","nonce","expires"]
let approvalFields:Set<String>=["kind","version","home","pet","edgeHash","decision","expires"]
func certificate(_ signed:Signed,_ now:Int,_ trusted:Set<String>,_ revoked:Set<String>)throws->[String:String] {
 let b=try parse(signed.block,certFields,"pet-certificate")
 let owner=try unhex(b["ownerKey"]!,32), pet=try unhex(b["petKey"]!,32)
 try require(trusted.contains(b["ownerKey"]!) && !revoked.contains(b["pet"]!))
 try require(derive("home",owner)==b["home"]! && derive("pet",pet)==b["pet"]!)
 try require(try seconds(b["notBefore"]!)<=now && now<seconds(b["expires"]!))
 try verifySignature(signed,b["ownerKey"]!)
 return b
}
func activeEdge(_ raw:String,_ certificates:[Signed],_ approvals:[Signed],_ now:Int,_ trusted:Set<String>,_ revoked:Set<String>,_ denied:Bool,_ revokedEdge:Bool)throws->Set<String> {
 try require(!denied && !revokedEdge && certificates.count==2 && approvals.count==2)
 let e=try parse(raw,edgeFields,"friend-edge")
 try require(e["petA"]! < e["petB"]! && !e["nonce"]!.isEmpty)
 let expiry=try seconds(e["expires"]!); try require(now<expiry)
 _=try unhex(e["certHashA"]!,32); _=try unhex(e["certHashB"]!,32)
 var ends:[String:[String:String]]=[:]
 for signed in certificates {
  let c=try certificate(signed,now,trusted,revoked), pet=c["pet"]!
  try require(ends[pet]==nil)
  let side=pet==e["petA"]! ? "A" : "B"
  try require(pet==e["pet\(side)"]! && hash(signed.block)==e["certHash\(side)"]!)
  ends[pet]=c
 }
 try require(ends.count==2)
 var approved:Set<String>=[]
 for signed in approvals {
  let a=try parse(signed.block,approvalFields,"friend-approval")
  guard let c=ends[a["pet"]!] else {throw Invalid.rejected}
  let expiryA=try seconds(a["expires"]!)
  try require(a["home"]==c["home"] && a["edgeHash"]==hash(raw) && a["decision"]=="approve" && now<expiryA && expiryA<=expiry)
  try require(!approved.contains(a["pet"]!))
  try verifySignature(signed,c["ownerKey"]!); approved.insert(a["pet"]!)
 }
 try require(approved==Set(ends.keys)); return approved
}
func distance(_ a:[String],_ b:[String])throws->Int {
 for address in [a,b] {
  try require(address.count==9)
  try require(address.allSatisfy{!$0.isEmpty && $0.utf8.count<=128 && $0.utf8.allSatisfy{(32...126).contains($0)}})
  try require(address[6].hasPrefix("plot1-")); _=try unhex(String(address[6].dropFirst(6)),32)
 }
 if a[0...2] != b[0...2] {return 172800}
 if a[3] != b[3] {return 86400}
 if a[4] != b[4] {return 28800}
 if a[5] != b[5] {return 10800}
 return a[6]==b[6] ? 0 : 3600
}
func allows(_ action:String,_ sender:String,_ recipient:String,_ active:Set<String>,_ blocked:Bool)->Bool {
 !blocked && ["visit","feed"].contains(action) && sender != recipient && active.contains(sender) && active.contains(recipient)
}
var count=0
func check(_ name:String,_ body:()throws->Bool) {
 count+=1
 do {if try !body() {fputs("FAIL: \(name)\n",stderr);exit(1)}} catch {fputs("FAIL: \(name): \(error)\n",stderr);exit(1)}
}
func accepts(_ body:()throws->Void)->Bool {do {try body();return true}catch{return false}}
let fixtureURL=URL(fileURLWithPath:CommandLine.arguments.count>1 ? CommandLine.arguments[1] : "Tests/SocialSpec/vectors.json")
let f=try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:fixtureURL))
for k in f.identities {
 let privateKey=try Curve25519.Signing.PrivateKey(rawRepresentation:unhex(k.seed,32)), key=privateKey.publicKey.rawRepresentation
 check("key \(k.name)"){hex(key)==k.publicKey}
 for (kind,expected) in [("home",k.homeID),("plot",k.plotID),("pet",k.petID)] {check("id \(k.name) \(kind)"){derive(kind,key)==expected}}
}
for c in f.certificateCases {check("certificate \(c.name)"){accepts{_=try certificate(f.certificates[c.certificate]!,c.now,Set(c.trustedKeys),Set(c.revokedPets))}==c.expected}}
let trusted=Set(f.identities.filter{$0.name.hasPrefix("owner")}.map(\.publicKey))
for (name,raw) in f.edges {check("edge hash \(name)"){hash(raw)==f.edgeHashes[name]!}}
for c in f.edgeCases {
 check("edge \(c.name)"){accepts{_=try activeEdge(f.edges[c.edge]!,c.certificates.map{f.certificates[$0]!},c.approvals.map{f.approvals[$0]!},c.now,trusted,Set(c.revokedPets),c.denied,c.revokedEdge)}==c.expected}
}
let active=try activeEdge(f.edges["ab"]!,[f.certificates["a"]!,f.certificates["b"]!],[f.approvals["a"]!,f.approvals["b"]!],500,trusted,[],false,false)
func pet(_ name:String)->String {f.identities.first{$0.name==name}!.petID}
for action in ["visit","feed"] {
 check("\(action) friend"){allows(action,pet("petA"),pet("petB"),active,false)}
 check("\(action) nonfriend"){!allows(action,pet("siblingA"),pet("petB"),active,false)}
 check("\(action) replacement"){!allows(action,pet("replacementB"),pet("petA"),active,false)}
 check("\(action) pending"){!allows(action,pet("petA"),pet("petB"),[],false)}
 check("\(action) blocked"){!allows(action,pet("petA"),pet("petB"),active,true)}
}
for c in f.distanceCases {
 check("distance \(c.name)"){try distance(c.a,c.b)==c.expected}
 check("symmetric \(c.name)"){try distance(c.b,c.a)==c.expected}
}
for (index,bad) in f.invalidAddresses.enumerated() {
 check("invalid address \(index)"){!accepts{_=try distance(bad,f.distanceCases[0].a)}}
 check("invalid reverse \(index)"){!accepts{_=try distance(f.distanceCases[0].a,bad)}}
}
// Generate input combinations only. The expected tier table is fixed in JSON,
// never calculated with distance(), and each direction is checked independently.
for firstDifference in 0..<9 {
 for variant in 0..<32 {
  var a=f.distanceCases[0].a, b=a
  for i in 0..<firstDifference where i != 6 {a[i]="shared-\(variant)-\(i)";b[i]=a[i]}
  for i in firstDifference..<9 {
   if i==6 {b[i]="plot1-"+String(repeating:variant%2==0 ? "a":"b",count:64)} else {b[i]="different-\(variant)-\(i)"}
  }
  let expected=f.generatedDistanceExpectedByFirstDifference[firstDifference]
  check("generated \(firstDifference)/\(variant)"){let d=try distance(a,b);return d==expected && d>=0 && d<=172800}
  check("generated symmetric \(firstDifference)/\(variant)"){try distance(b,a)==expected}
 }
}
print("PASS: \(count) offline assertions; \(f.certificateCases.count) certificate cases; \(f.edgeCases.count) edge cases; 288 generated address pairs. No network or product state used.")
