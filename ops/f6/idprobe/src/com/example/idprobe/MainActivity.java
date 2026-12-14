package com.example.idprobe;

import android.app.Activity;
import android.os.Bundle;
import android.telephony.SubscriptionInfo;
import android.telephony.SubscriptionManager;
import android.telephony.TelephonyManager;
import android.widget.TextView;
import android.util.Log;

/** Minimal probe: reads device identity through the real public Telephony API.
 *  Results go to logcat (tag IDPROBE) and to the on-screen TextView. */
public class MainActivity extends Activity {
    static final String TAG = "IDPROBE";

    static String safe(String label, Object v) {
        String s = (v == null) ? "<null>" : String.valueOf(v);
        Log.i(TAG, label + " = " + s);
        return label + " = " + s + "\n";
    }

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        TextView tv = new TextView(this);
        tv.setTextSize(14);
        StringBuilder out = new StringBuilder();

        TelephonyManager tm = (TelephonyManager) getSystemService(TELEPHONY_SERVICE);
        out.append(safe("phoneType", tm.getPhoneType()));
        out.append(safe("simState", tm.getSimState()));
        out.append(safe("networkOperatorName", tm.getNetworkOperatorName()));
        out.append(safe("networkOperator", tm.getNetworkOperator()));
        out.append(safe("simOperator", tm.getSimOperator()));
        out.append(safe("simOperatorName", tm.getSimOperatorName()));

        SubscriptionManager sm = SubscriptionManager.from(this);
        java.util.List<SubscriptionInfo> subs = sm.getActiveSubscriptionInfoList();
        out.append(safe("activeSubCount", subs == null ? -1 : subs.size()));
        int subId = SubscriptionManager.getDefaultSubscriptionId();
        out.append(safe("defaultSubId", subId));

        if (subs != null) for (SubscriptionInfo si : subs) {
            out.append(safe("sub[" + si.getSubscriptionId() + "].displayName", si.getDisplayName()));
            out.append(safe("sub[" + si.getSubscriptionId() + "].number", si.getNumber()));
            out.append(safe("sub[" + si.getSubscriptionId() + "].iccid", si.getIccId()));
            out.append(safe("sub[" + si.getSubscriptionId() + "].mcc", si.getMcc()));
            out.append(safe("sub[" + si.getSubscriptionId() + "].mnc", si.getMnc()));
            out.append(safe("sub[" + si.getSubscriptionId() + "].country", si.getCountryIso()));
        }

        // number requires READ_PHONE_STATE / READ_SMS (not privileged)
        out.append(safe("line1Number", tm.getLine1Number()));
        out.append(safe("subscriberId(imsi)", tm.getSubscriberId()));
        out.append(safe("simSerialNumber(iccid)", tm.getSimSerialNumber()));
        out.append(safe("deviceId(imei)", tm.getDeviceId()));
        out.append(safe("imei(slot0)", tm.getImei(0)));
        out.append(safe("meid(slot0)", tm.getMeid(0)));

        Log.i(TAG, "===== IDPROBE REPORT =====");
        tv.setText(out.toString());
        setContentView(tv);
    }
}
