package com.tapomymac.android;

import android.content.Context;
import android.content.res.ColorStateList;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

final class CameraUi {
    static final int BACKGROUND = 0xff111d2b;
    static final int PANEL = 0xff1b2d40;
    static final int INK = 0xffe8f0f5;
    static final int SECONDARY = 0xffafc4d5;
    static final int TEAL = 0xff83d9cb;
    static final int AMBER = 0xffffc078;

    static int dp(Context context, float size) {
        return Math.round(size * context.getResources().getDisplayMetrics().density);
    }

    static LinearLayout column(Context context) {
        LinearLayout column = new LinearLayout(context);
        column.setOrientation(LinearLayout.VERTICAL);
        return column;
    }

    static LinearLayout row(Context context) {
        LinearLayout row = new LinearLayout(context);
        row.setGravity(Gravity.CENTER_VERTICAL);
        return row;
    }

    static TextView text(Context context, String value, int size, int color) {
        TextView text = new TextView(context);
        text.setText(value);
        text.setTextSize(size);
        text.setTextColor(color);
        return text;
    }

    static TextView heading(Context context, String value, int size) {
        TextView text = text(context, value, size, INK);
        text.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        return text;
    }

    static void pad(View view, int left, int top, int right, int bottom) {
        Context context = view.getContext();
        view.setPadding(dp(context, left), dp(context, top), dp(context, right), dp(context, bottom));
    }

    static void add(LinearLayout column, View view, int topMargin) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = dp(column.getContext(), topMargin);
        column.addView(view, params);
    }

    static GradientDrawable shape(Context context, int color, int radius) {
        GradientDrawable shape = new GradientDrawable();
        shape.setColor(color);
        shape.setCornerRadius(dp(context, radius));
        return shape;
    }

    static void interactive(View view, int fill) {
        GradientDrawable shape = shape(view.getContext(), fill, 10);
        view.setBackground(new RippleDrawable(ColorStateList.valueOf(0x337bd6c7), shape, null));
        view.setFocusable(true);
    }

    static Button button(Context context, String title, boolean prominent, Runnable action) {
        Button button = new Button(context);
        button.setAllCaps(false);
        button.setText(title);
        button.setTextColor(prominent ? BACKGROUND : TEAL);
        button.setTextSize(14);
        button.setMinHeight(dp(context, 48));
        button.setMinimumHeight(dp(context, 48));
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        pad(button, 12, 5, 12, 5);
        interactive(button, prominent ? TEAL : PANEL);
        button.setOnClickListener(view -> action.run());
        return button;
    }

    static void distribute(LinearLayout row, View view) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, -2, 1);
        if (row.getChildCount() > 0) params.leftMargin = dp(row.getContext(), 8);
        row.addView(view, params);
    }
}
