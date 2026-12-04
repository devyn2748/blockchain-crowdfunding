"""Flask front end for the Campaign_funds contract running on a local Anvil chain.

Pages
  /            donor view: campaign totals, donate, what the money paid for, refunds
  /organizer   organizer: upload a receipt (hashed), request reimbursement
  /reviewer    auditor: check the receipt hash, sign + approve, reject, release funds
  /ledger      the chain itself: recent blocks and the contract's hash-linked audit log
"""

import json
import os
from datetime import datetime
from pathlib import Path

from flask import Flask, abort, flash, redirect, render_template, request, send_file, url_for
from web3 import Web3
from web3.exceptions import ContractLogicError

ROOT = Path(__file__).resolve().parent.parent
RECEIPTS = Path(__file__).resolve().parent / "receipts"  # off-chain storage, reviewer only
RECEIPTS.mkdir(exist_ok=True)

RPC_URL = os.environ.get("RPC_URL", "http://127.0.0.1:8545")
w3 = Web3(Web3.HTTPProvider(RPC_URL))

app = Flask(__name__)
app.secret_key = "local-demo-only"

STATUS = ["Pending", "Approved", "Rejected", "Paid"]
ACTIONS = {1: "Donation", 2: "Payout requested", 3: "Approved (signed)", 4: "Rejected",
           5: "Funds released", 6: "Refund", 7: "Refunds opened"}


def load_contract():
    """ABI comes from forge build, the address from the latest forge script broadcast."""
    abi = json.loads((ROOT / "out/compaign.sol/Campaign_funds.json").read_text())["abi"]
    address = os.environ.get("CONTRACT")
    if not address:
        run = json.loads((ROOT / "broadcast/Deploy.s.sol/31337/run-latest.json").read_text())
        address = next(t["contractAddress"] for t in run["transactions"] if t["contractName"] == "Campaign_funds")
    return w3.eth.contract(address=Web3.to_checksum_address(address), abi=abi)


contract = load_contract()


def eth(wei):
    return float(Web3.from_wei(wei, "ether"))


def short(h, n=10):
    h = h if isinstance(h, str) else "0x" + bytes(h).hex()
    return h[:n] + "…" + h[-4:]


def when(ts):
    return datetime.fromtimestamp(ts).strftime("%b %d, %Y %I:%M %p")


app.jinja_env.filters.update(eth=eth, short=short, when=when)


def roles():
    accounts = w3.eth.accounts
    organizer = contract.functions.organizer().call()
    auditor = contract.functions.auditor().call()
    donors = [a for a in accounts if a not in (organizer, auditor)][:4]
    names = {organizer: "Organizer (Little Steps Daycare)", auditor: "Independent auditor"}
    for i, d in enumerate(donors):
        names[d] = f"Donor {chr(65 + i)}"
    return organizer, auditor, donors, names


def campaign_state():
    c = contract.functions
    raised = c.totalRaised().call()
    goal = c.goal().call()
    return {
        "title": c.title().call(),
        "goal": goal,
        "raised": raised,
        "released": c.totalReleased().call(),
        "balance": c.getBalance().call(),
        "deadline": c.deadline().call(),
        "now": w3.eth.get_block("latest")["timestamp"],
        "donor_count": c.donorCount().call(),
        "refunds_enabled": c.refundsEnabled().call(),
        "refund_pool": c.refundPool().call(),
        "percent": min(100, round(raised * 100 / goal)) if goal else 0,
        "address": contract.address,
        "head": "0x" + bytes(c.lastHash().call()).hex(),
    }


def all_requests():
    out = []
    for i in range(contract.functions.nextRequestId().call()):
        r = contract.functions.getRequest(i).call()
        out.append({
            "id": i, "recipient": r[0], "amount": r[1], "hash": "0x" + bytes(r[2]).hex(),
            "description": r[3], "status": STATUS[r[4]], "created": r[5],
            "signature": "0x" + bytes(contract.functions.approvalSignatures(i).call()).hex(),
        })
    return out


def send(fn, sender, value=0):
    """Send a transaction from one of Anvil's unlocked accounts and surface revert reasons."""
    try:
        tx = fn.transact({"from": sender, "value": value})
        receipt = w3.eth.wait_for_transaction_receipt(tx)
        flash(f"Confirmed in block #{receipt['blockNumber']} (tx {short(tx.hex())})", "ok")
        return True
    except ContractLogicError as e:
        flash(f"Rejected by the contract: {clean(e)}", "error")
    except Exception as e:  # noqa: BLE001 - show anything else to the user too
        flash(f"Transaction failed: {clean(e)}", "error")
    return False


def clean(e):
    msg = str(e.args[0] if e.args else e)
    return msg.replace("execution reverted: ", "").strip("'\"")


def receipt_path(hash_hex):
    matches = list(RECEIPTS.glob(hash_hex + ".*"))
    return matches[0] if matches else None


# ---------------- donor / public view ----------------

@app.route("/")
def campaign():
    organizer, auditor, donors, names = roles()
    donor = request.args.get("as", donors[0])
    s = campaign_state()
    reqs = all_requests()
    return render_template(
        "compaign.html", s=s, requests=reqs, donors=donors, names=names, donor=donor,
        my_donation=contract.functions.donations(donor).call(),
        donor_balance=w3.eth.get_balance(donor),
        spent=[r for r in reqs if r["status"] == "Paid"],
    )


@app.post("/donate")
def donate():
    donor = request.form["donor"]
    try:
        value = Web3.to_wei(request.form["amount"], "ether")
    except Exception:  # noqa: BLE001
        flash("Enter an amount in ETH", "error")
        return redirect(url_for("campaign", **{"as": donor}))
    send(contract.functions.donate(), donor, value)
    return redirect(url_for("campaign", **{"as": donor}))


@app.post("/refund")
def refund():
    donor = request.form["donor"]
    send(contract.functions.refund(), donor)
    return redirect(url_for("campaign", **{"as": donor}))


# ---------------- organizer ----------------

@app.route("/organizer")
def organizer_page():
    organizer, auditor, donors, names = roles()
    return render_template("organizer.html", s=campaign_state(), requests=all_requests(),
                           organizer=organizer, names=names)


@app.post("/organizer/request")
def organizer_request():
    organizer, *_ = roles()
    file = request.files.get("receipt")
    if not file or not file.filename:
        flash("Attach the receipt or proof of payment", "error")
        return redirect(url_for("organizer_page"))
    data = file.read()
    receipt_hash = Web3.keccak(data)  # same keccak256 the contract and reviewer use
    hash_hex = "0x" + receipt_hash.hex().removeprefix("0x")
    ext = Path(file.filename).suffix.lower() or ".bin"
    (RECEIPTS / f"{hash_hex}{ext}").write_bytes(data)  # the file stays off-chain
    try:
        amount = Web3.to_wei(request.form["amount"], "ether")
    except Exception:  # noqa: BLE001
        flash("Enter an amount in ETH", "error")
        return redirect(url_for("organizer_page"))
    if send(contract.functions.requestPayout(amount, receipt_hash, request.form["description"].strip()), organizer):
        flash(f"Receipt hashed with keccak256: {hash_hex}. Only this hash went on-chain.", "ok")
    return redirect(url_for("organizer_page"))


# ---------------- reviewer / auditor ----------------

@app.route("/reviewer")
def reviewer_page():
    organizer, auditor, donors, names = roles()
    reqs = all_requests()
    for r in reqs:
        p = receipt_path(r["hash"])
        r["has_file"] = p is not None
        # re-hash the stored file and compare with what is on-chain
        r["file_matches"] = p is not None and "0x" + Web3.keccak(p.read_bytes()).hex().removeprefix("0x") == r["hash"]
        r["digest"] = "0x" + bytes(contract.functions.approvalDigest(r["id"]).call()).hex()
    return render_template("reviewer.html", s=campaign_state(), requests=reqs, auditor=auditor, names=names)


@app.route("/reviewer/receipt/<int:rid>")
def reviewer_receipt(rid):
    r = contract.functions.getRequest(rid).call()
    p = receipt_path("0x" + bytes(r[2]).hex())
    if not p:
        abort(404)
    return send_file(p)


@app.post("/reviewer/approve/<int:rid>")
def reviewer_approve(rid):
    _, auditor, *_ = roles()
    digest = contract.functions.approvalDigest(rid).call()
    # eth_sign on the auditor's account: ECDSA over "\x19Ethereum Signed Message:\n32" + digest
    signature = w3.eth.sign(auditor, data=digest)
    if send(contract.functions.approveRequest(rid, signature), auditor):
        flash(f"Auditor signature stored on-chain: {short(signature.hex(), 18)}", "ok")
    return redirect(url_for("reviewer_page"))


@app.post("/reviewer/reject/<int:rid>")
def reviewer_reject(rid):
    _, auditor, *_ = roles()
    send(contract.functions.rejectRequest(rid), auditor)
    return redirect(url_for("reviewer_page"))


@app.post("/reviewer/release/<int:rid>")
def reviewer_release(rid):
    _, auditor, *_ = roles()
    send(contract.functions.releaseFunds(rid), auditor)
    return redirect(url_for("reviewer_page"))


@app.post("/reviewer/refunds")
def reviewer_refunds():
    _, auditor, *_ = roles()
    send(contract.functions.enableRefunds(), auditor)
    return redirect(url_for("reviewer_page"))


@app.post("/demo/skip")
def demo_skip():
    """Demo helper: move the local chain's clock past the deadline (Anvil only)."""
    w3.provider.make_request("evm_increaseTime", [8 * 24 * 3600])
    w3.provider.make_request("evm_mine", [])
    flash("Local chain clock moved forward 8 days (campaign deadline passed)", "ok")
    return redirect(request.referrer or url_for("reviewer_page"))


# ---------------- ledger ----------------

@app.route("/ledger")
def ledger():
    _, _, _, names = roles()
    entries = []
    prev = b"\x00" * 32
    for i in range(contract.functions.auditLogLength().call()):
        e = contract.functions.auditLog(i).call()
        action, actor, amount, ref, ts, prev_hash, h = e
        recomputed = Web3.keccak(w3.codec.encode(
            ["bytes32", "uint8", "address", "uint256", "uint256", "uint256"],
            [prev, action, actor, amount, ref, ts]))
        entries.append({"i": i, "action": ACTIONS.get(action, action), "actor": names.get(actor, actor),
                        "amount": amount, "ref": ref, "ts": ts, "prev": "0x" + bytes(prev_hash).hex(),
                        "hash": "0x" + bytes(h).hex(), "ok": recomputed == h and prev_hash == prev})
        prev = h
    latest = w3.eth.block_number
    blocks = []
    for n in range(latest, max(-1, latest - 8), -1):
        b = w3.eth.get_block(n)
        blocks.append({"number": n, "hash": b["hash"].hex(), "parent": b["parentHash"].hex(),
                       "txs": len(b["transactions"]), "ts": b["timestamp"]})
    for i in range(len(blocks) - 1):
        blocks[i]["links"] = blocks[i]["parent"] == blocks[i + 1]["hash"]
    return render_template("ledger.html", s=campaign_state(), entries=entries, blocks=blocks,
                           chain_ok=contract.functions.verifyAuditLog().call())


if __name__ == "__main__":
    app.run(port=int(os.environ.get("PORT", 5050)), debug=False)
